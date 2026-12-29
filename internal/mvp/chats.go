package mvp

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

type Chat struct {
	Saved bool   `json:"saved,omitempty"`
	ID    string `json:"id"`
	Type  string `json:"type"`
	Title string `json:"title,omitempty"`
	// Official marks the one chat the server writes to. The client uses it to
	// show the verified header and to refuse a composer.
	Official    bool     `json:"official,omitempty"`
	Peer        *User    `json:"peer,omitempty"`
	LastMessage *Message `json:"last_message,omitempty"`
	UnreadCount int      `json:"unread_count"`
	LastSeq     int64    `json:"last_seq"`
	CreatedAt   string   `json:"created_at"`
	// CreatedBy is the user who created the chat. In a direct chat it is the
	// only side allowed to send the first MLS commit (see mls_commit.go), so a
	// client that does not see itself here must wait for the creator's Welcome
	// instead of creating its own epoch-1 group. Empty for system chats and
	// legacy/restored rows that have no creator.
	CreatedBy string `json:"created_by"`

	// Delivery state of the other side, for direct chats. Zero means "no
	// confirmation", never "read everything": a client must not draw a second
	// tick it did not receive.
	PeerReadSeq      int64 `json:"peer_read_seq"`
	PeerDeliveredSeq int64 `json:"peer_delivered_seq"`

	// Per-member list preferences. Pinned chats stay on top; muted chats keep
	// counting but must not interrupt. Both are private to the caller.
	Pinned     bool   `json:"pinned,omitempty"`
	MutedUntil string `json:"muted_until,omitempty"`

	// Roster facts. A group header says "12 участников", and the owner-only
	// actions (rename, add, remove) need the caller's role without a second
	// request.
	MemberCount int    `json:"member_count,omitempty"`
	MyRole      string `json:"my_role,omitempty"`
}

// Reaction is one emoji on one message, aggregated for the viewer. Me tells the
// client whether to draw the chip as pressed without a second request.
type Reaction struct {
	Emoji string `json:"emoji"`
	Count int    `json:"count"`
	Me    bool   `json:"me"`
}

type Message struct {
	ID             string          `json:"message_id"`
	ChatID         string          `json:"chat_id"`
	ChatSeq        int64           `json:"chat_seq"`
	SenderID       string          `json:"sender_id"`
	SenderDeviceID string          `json:"sender_device_id"`
	ClientMsgID    string          `json:"client_msg_id"`
	Type           string          `json:"type"`
	Payload        json.RawMessage `json:"payload"`
	ReplyTo        *string         `json:"reply_to,omitempty"`
	CreatedAt      string          `json:"created_at"`
	EditedAt       string          `json:"edited_at,omitempty"`
	DeletedAt      string          `json:"deleted_at,omitempty"`
	Reactions      []Reaction      `json:"reactions,omitempty"`
}

func (s *Server) CreateDirectChat(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		PeerID string `json:"peer_id"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.PeerID == "" || req.PeerID == c.UserID {
		writeError(w, http.StatusBadRequest, "invalid_request", "peer_id must be another user")
		return
	}
	if req.PeerID == SystemUserID {
		writeError(w, http.StatusForbidden, "system_account",
			"NEXUS is reachable through its system chat, not a direct chat")
		return
	}
	ctx := r.Context()
	if _, err := s.loadUser(ctx, req.PeerID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "peer not found")
		return
	}
	blocked, err := s.isBlockedEither(ctx, c.UserID, req.PeerID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if blocked {
		writeError(w, http.StatusForbidden, "blocked", "user is blocked")
		return
	}
	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	if st.Level == trust.LevelBlocked {
		writeError(w, http.StatusForbidden, "account_blocked", "this account cannot start chats")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "chat:day", Window: 24 * time.Hour, Limit: st.Limits.NewChatsPerDay}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		s.trust.RecordViolation(ctx, c.UserID, c.DeviceID, "rate_limited_chat")
		writeLimit(w, dec, "too many new conversations today")
		return
	}

	// "Find or create" must be one transaction serialized per unordered user
	// pair. Without the advisory lock two devices (or a duplicate action that
	// raced past the client's single-flight) both saw "no direct chat" and each
	// inserted one — the pair ended up with two parallel direct conversations.
	// The chat is still created lazily: only an explicit POST /v1/chats/direct
	// (the client's first real action) reaches this code.
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, `
		SELECT pg_advisory_xact_lock(hashtextextended(
			least($1::text, $2::text) || ':' || greatest($1::text, $2::text), 0))`,
		c.UserID, req.PeerID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var chatID string
	err = tx.QueryRow(ctx, `
		SELECT c.id FROM chats c
		WHERE c.type = 'direct' AND c.deleted_at IS NULL
		  AND (SELECT count(*) FROM chat_members m WHERE m.chat_id = c.id AND m.left_at IS NULL) = 2
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $1)
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $2)
		LIMIT 1`, c.UserID, req.PeerID).Scan(&chatID)
	if isNoRows(err) {
		chatID = newULID()
		if _, err := tx.Exec(ctx, `
			INSERT INTO chats (id, type, created_by, encryption) VALUES ($1, 'direct', $2, 'mls')`,
			chatID, c.UserID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "chat")
			return
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO chat_members (chat_id, user_id, role) VALUES ($1, $2, 'member'), ($1, $3, 'member')`,
			chatID, c.UserID, req.PeerID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "members")
			return
		}
	} else if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}

	chat, err := s.loadChat(ctx, chatID, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "load chat")
		return
	}
	writeJSON(w, http.StatusOK, chat)
}

func (s *Server) ListChats(w http.ResponseWriter, r *http.Request, c session.Claims) {
	rows, err := s.pool.Query(r.Context(), `
		SELECT c.id, c.type, coalesce(c.title, ''), c.last_seq, c.created_at, coalesce(c.created_by, ''),
		       coalesce(rs.last_read_seq, 0),
		       lm.id, lm.chat_seq, lm.sender_id, lm.sender_device_id, lm.client_msg_id,
		       lm.type, lm.payload, lm.reply_to, lm.created_at,
		       (SELECT count(*) FROM messages m2
		        WHERE m2.chat_id = c.id AND m2.chat_seq > coalesce(rs.last_read_seq, 0)
		          AND m2.deleted_at IS NULL AND m2.sender_id <> $1
		          -- A commit/proposal is bookkeeping, not a message: counting
		          -- it would show "3" for a group where nobody said a word.
		          AND m2.type NOT IN ('mls_commit', 'mls_proposal')) AS unread,
		       coalesce(pr.read_seq, 0),
		       coalesce(pd.delivered_seq, 0),
		       cm.pinned_at, cm.muted_until,
		       (SELECT count(*) FROM chat_members cmc
		        WHERE cmc.chat_id = c.id AND cmc.left_at IS NULL),
		       cm.role,c.saved
		FROM chats c
		JOIN chat_members cm ON cm.chat_id = c.id AND cm.user_id = $1 AND cm.left_at IS NULL
		LEFT JOIN read_state rs ON rs.chat_id = c.id AND rs.user_id = $1
		-- Direct: the other member's marker. Group: the slowest member's, so a
		-- second tick means "everybody has it" and not "somebody has it".
		LEFT JOIN LATERAL (
			SELECT CASE WHEN c.type = 'direct'
			            THEN max(coalesce(rs2.last_read_seq, 0))
			            ELSE min(coalesce(rs2.last_read_seq, 0)) END AS read_seq
			FROM chat_members cm2
			LEFT JOIN read_state rs2
			       ON rs2.chat_id = c.id AND rs2.user_id = cm2.user_id
			WHERE cm2.chat_id = c.id AND cm2.user_id <> $1 AND cm2.left_at IS NULL
		) pr ON c.type IN ('direct', 'group')
		LEFT JOIN LATERAL (
			SELECT CASE WHEN c.type = 'direct'
			            THEN max(coalesce(ds.delivered_seq, 0))
			            ELSE min(coalesce(ds.delivered_seq, 0)) END AS delivered_seq
			FROM chat_members cm2
			LEFT JOIN delivery_state ds
			       ON ds.chat_id = c.id AND ds.user_id = cm2.user_id
			WHERE cm2.chat_id = c.id AND cm2.user_id <> $1 AND cm2.left_at IS NULL
		) pd ON c.type IN ('direct', 'group')
		LEFT JOIN LATERAL (
			SELECT * FROM messages m
			WHERE m.chat_id = c.id AND m.deleted_at IS NULL
			  -- Коммит/пропозал — не сообщение: превью «последнее» должно
			  -- быть тем, что человек сказал, а не служебным конвертом.
			  AND m.type NOT IN ('mls_commit', 'mls_proposal')
			ORDER BY m.chat_seq DESC LIMIT 1
		) lm ON true
		WHERE c.deleted_at IS NULL
		ORDER BY c.saved DESC, (cm.pinned_at IS NOT NULL) DESC,
		         coalesce(lm.created_at, c.created_at) DESC
		LIMIT 100`, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	out := []Chat{}
	for rows.Next() {
		var chat Chat
		var created time.Time
		var lastRead int64
		var lmID, lmSender, lmDevice, lmClient, lmType *string
		var lmSeq *int64
		var lmPayload []byte
		var lmReply *string
		var lmCreated *time.Time
		var pinnedAt, mutedUntil *time.Time
		if err := rows.Scan(&chat.ID, &chat.Type, &chat.Title, &chat.LastSeq, &created, &chat.CreatedBy, &lastRead,
			&lmID, &lmSeq, &lmSender, &lmDevice, &lmClient, &lmType, &lmPayload, &lmReply, &lmCreated,
			&chat.UnreadCount, &chat.PeerReadSeq, &chat.PeerDeliveredSeq,
			&pinnedAt, &mutedUntil, &chat.MemberCount, &chat.MyRole, &chat.Saved); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "scan")
			return
		}
		chat.CreatedAt = created.UTC().Format(time.RFC3339)
		chat.Pinned = pinnedAt != nil
		if mutedUntil != nil {
			chat.MutedUntil = mutedUntil.UTC().Format(time.RFC3339)
		}
		if lmID != nil && lmSeq != nil && lmCreated != nil {
			chat.LastMessage = &Message{
				ID: *lmID, ChatSeq: *lmSeq, ChatID: chat.ID,
				SenderID: deref(lmSender), SenderDeviceID: deref(lmDevice),
				ClientMsgID: deref(lmClient), Type: deref(lmType),
				Payload: json.RawMessage(lmPayload), ReplyTo: lmReply,
				CreatedAt: lmCreated.UTC().Format(time.RFC3339),
			}
		}
		if chat.Type == "direct" || chat.Type == "system" {
			chat.Peer = s.peerOf(r, chat.ID, c.UserID)
		}
		chat.Official = chat.Type == "system"
		out = append(out, chat)
	}
	if rows.Err() != nil {
		writeError(w, 500, "internal", "chat list")
		return
	}
	// Accounts registered before migration 0023 get a notebook on first list.
	// The normal read path does not acquire any write locks.
	if len(out) == 0 || !out[0].Saved {
		saved, err := s.savedChat(r.Context(), c.UserID)
		if err != nil {
			writeError(w, 500, "internal", "saved chat")
			return
		}
		if len(out) == 100 {
			out = out[:99]
		}
		out = append([]Chat{saved}, out...)
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) loadChat(ctx context.Context, chatID, userID string) (Chat, error) {
	var chat Chat
	var created time.Time
	var pinnedAt, mutedUntil *time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT c.id, c.type, coalesce(c.title, ''), c.last_seq, c.created_at, coalesce(c.created_by, ''),
		       cm.pinned_at, cm.muted_until,
		       (SELECT count(*) FROM chat_members cmc
		        WHERE cmc.chat_id = c.id AND cmc.left_at IS NULL),
		       cm.role,c.saved
		FROM chats c JOIN chat_members cm ON cm.chat_id = c.id
		WHERE c.id = $1 AND cm.user_id = $2 AND cm.left_at IS NULL`, chatID, userID).
		Scan(&chat.ID, &chat.Type, &chat.Title, &chat.LastSeq, &created, &chat.CreatedBy, &pinnedAt, &mutedUntil,
			&chat.MemberCount, &chat.MyRole, &chat.Saved)
	if err != nil {
		return chat, err
	}
	chat.CreatedAt = created.UTC().Format(time.RFC3339)
	chat.Pinned = pinnedAt != nil
	if mutedUntil != nil {
		chat.MutedUntil = mutedUntil.UTC().Format(time.RFC3339)
	}
	if chat.Type == "direct" || chat.Type == "system" {
		chat.Peer = s.peerOfID(chatID, userID)
	}
	chat.Official = chat.Type == "system"

	// A chat opened by id (deep link, notification) must show the same ticks as
	// the same chat opened from the list. Direct uses the peer's marker, group
	// the slowest member's; other types have no meaningful receipt.
	if chat.Type == "direct" || chat.Type == "group" {
		_ = s.pool.QueryRow(ctx, `
			SELECT CASE WHEN $3 = 'direct' THEN max(coalesce(rs.last_read_seq, 0))
			            ELSE min(coalesce(rs.last_read_seq, 0)) END,
			       CASE WHEN $3 = 'direct' THEN max(coalesce(ds.delivered_seq, 0))
			            ELSE min(coalesce(ds.delivered_seq, 0)) END
			FROM chat_members cm2
			LEFT JOIN read_state rs ON rs.chat_id = cm2.chat_id AND rs.user_id = cm2.user_id
			LEFT JOIN delivery_state ds ON ds.chat_id = cm2.chat_id AND ds.user_id = cm2.user_id
			WHERE cm2.chat_id = $1 AND cm2.user_id <> $2 AND cm2.left_at IS NULL`,
			chatID, userID, chat.Type).Scan(&chat.PeerReadSeq, &chat.PeerDeliveredSeq)
	}
	// unread_count is part of the Chat contract, not a list-only field: a client
	// that applies the create/PATCH response instead of refetching the list must
	// not see the badge silently reset to zero. Same predicate as ListChats on
	// purpose — own messages and MLS bookkeeping never count.
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM messages m
		LEFT JOIN read_state rs ON rs.chat_id = m.chat_id AND rs.user_id = $2
		WHERE m.chat_id = $1 AND m.chat_seq > coalesce(rs.last_read_seq, 0)
		  AND m.deleted_at IS NULL AND m.sender_id <> $2
		  AND m.type NOT IN ('mls_commit', 'mls_proposal')`, chatID, userID).
		Scan(&chat.UnreadCount)
	return chat, nil
}

func (s *Server) peerOf(r *http.Request, chatID, userID string) *User {
	return s.peerOfID(chatID, userID)
}

func (s *Server) peerOfID(chatID, userID string) *User {
	var u User
	var avatar *string
	err := s.pool.QueryRow(context.Background(), `
		SELECT u.id, coalesce(u.username, ''), u.display_name, coalesce(u.bio, ''), u.verified,
		       u.is_system, u.avatar_media_id
		FROM chat_members cm JOIN users u ON u.id = cm.user_id
		WHERE cm.chat_id = $1 AND cm.user_id <> $2 AND cm.left_at IS NULL LIMIT 1`, chatID, userID).
		Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio, &u.Verified, &u.Official, &avatar)
	if err != nil {
		return nil
	}
	u.AvatarURL = avatarPath(avatar)
	return &u
}

func (s *Server) GetMessages(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	limit := 50
	if v := r.URL.Query().Get("limit"); v != "" {
		if n, err := parsePositive(v); err == nil && n <= 200 {
			limit = int(n)
		}
	}
	var before int64 = 1 << 62
	if v := r.URL.Query().Get("before_seq"); v != "" {
		if n, err := parsePositive(v); err == nil {
			before = n
		}
	}
	rows, err := s.pool.Query(r.Context(), `
		SELECT id, chat_id, chat_seq, sender_id, sender_device_id, client_msg_id, type, payload,
		       reply_to, created_at, edited_at, deleted_at
		FROM messages
		WHERE chat_id = $1 AND chat_seq < $2
		ORDER BY chat_seq DESC LIMIT $3`, chatID, before, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	out := []Message{}
	for rows.Next() {
		var m Message
		var created time.Time
		var edited, deleted *time.Time
		var payload []byte
		if err := rows.Scan(&m.ID, &m.ChatID, &m.ChatSeq, &m.SenderID, &m.SenderDeviceID,
			&m.ClientMsgID, &m.Type, &payload, &m.ReplyTo, &created, &edited, &deleted); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "scan")
			return
		}
		m.Payload = json.RawMessage(payload)
		m.CreatedAt = created.UTC().Format(time.RFC3339)
		if edited != nil {
			m.EditedAt = edited.UTC().Format(time.RFC3339)
		}
		if deleted != nil {
			m.DeletedAt = deleted.UTC().Format(time.RFC3339)
		}
		out = append(out, m)
	}
	rows.Close()
	// One grouped query for the page instead of one per bubble. A failure here
	// must not hide the messages themselves: reactions are decoration.
	if len(out) > 0 {
		ids := make([]string, len(out))
		for i := range out {
			ids[i] = out[i].ID
		}
		if grouped, err := s.reactionsFor(r.Context(), ids, c.UserID); err == nil {
			for i := range out {
				out[i].Reactions = grouped[out[i].ID]
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"messages": out, "has_more": len(out) == limit})
}

// reactionsFor returns the emoji chips for a page of messages. Ordering is by
// first appearance so the row does not jump around when a count changes.
func (s *Server) reactionsFor(ctx context.Context, messageIDs []string, viewer string) (map[string][]Reaction, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT message_id, emoji, count(*), bool_or(user_id = $2)
		FROM message_reactions
		WHERE message_id = ANY($1)
		GROUP BY message_id, emoji
		ORDER BY min(created_at)`, messageIDs, viewer)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string][]Reaction{}
	for rows.Next() {
		var messageID string
		var r Reaction
		if err := rows.Scan(&messageID, &r.Emoji, &r.Count, &r.Me); err != nil {
			return nil, err
		}
		out[messageID] = append(out[messageID], r)
	}
	return out, rows.Err()
}

func (s *Server) SendMessage(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	role, err := s.membership(r, chatID, c.UserID)
	if err != nil || role == "banned" {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	// The system chat is read-only for people. Its messages are authored by
	// the server and verified as such; accepting a user envelope there would
	// let anyone put words into the official account's mouth.
	var kind string
	if err := s.pool.QueryRow(r.Context(), `SELECT type FROM chats WHERE id = $1`, chatID).
		Scan(&kind); err == nil && kind == "system" {
		writeError(w, http.StatusForbidden, "system_chat_readonly",
			"the NEXUS chat is read-only")
		return
	}
	var req struct {
		ClientMsgID string          `json:"client_msg_id"`
		Type        string          `json:"type"`
		Payload     json.RawMessage `json:"payload"`
		ReplyTo     *string         `json:"reply_to"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Type != "mls_application" && req.Type != "mls_commit" && req.Type != "mls_proposal" {
		writeError(w, http.StatusBadRequest, "invalid_type", "only MLS envelope types are accepted")
		return
	}
	// 256 KiB fits an MLS envelope whose plaintext carries a media descriptor:
	// a 24 KiB thumbnail, its key and the file metadata. The ciphertext is
	// hex-encoded on the wire, so every plaintext byte costs two here.
	if len(req.Payload) == 0 || len(req.Payload) > 256*1024 {
		writeError(w, http.StatusBadRequest, "invalid_payload", "payload must be 1..262144 bytes")
		return
	}
	if req.Type == "mls_application" && !applicationEnvelope.Match(req.Payload) {
		writeError(w, http.StatusBadRequest, "invalid_payload", "expected an encrypted message envelope")
		return
	}
	// A reply may only point at a live message in the same chat. Without this
	// check an id from another conversation would be accepted by the foreign
	// key and the quote would dangle.
	if req.ReplyTo != nil {
		var ok bool
		if err := s.pool.QueryRow(r.Context(), `
			SELECT EXISTS(SELECT 1 FROM messages
			WHERE id = $1 AND chat_id = $2 AND deleted_at IS NULL)`,
			*req.ReplyTo, chatID).Scan(&ok); err != nil || !ok {
			writeError(w, http.StatusBadRequest, "invalid_reply", "reply target is not in this chat")
			return
		}
	}
	ctx := r.Context()
	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	if st.Level == trust.LevelBlocked {
		writeError(w, http.StatusForbidden, "account_blocked", "this account cannot send messages")
		return
	}
	dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "msg:min", Window: time.Minute, Limit: st.Limits.MessagesPerMinute})
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		s.trust.RecordViolation(ctx, c.UserID, c.DeviceID, "rate_limited_message")
		writeLimit(w, dec, "too many messages, slow down")
		return
	}
	// A freshly joined group member gets a much smaller per-chat budget. This
	// is where automated "join and blast" behaviour is stopped, without the
	// server reading a single message: it counts envelopes, not content.
	var chatType string
	var joined time.Time
	if err := s.pool.QueryRow(ctx, `
		SELECT c.type, m.joined_at FROM chats c
		JOIN chat_members m ON m.chat_id = c.id AND m.user_id = $2
		WHERE c.id = $1`, chatID, c.UserID).Scan(&chatType, &joined); err == nil {
		if chatType == "group" && time.Since(joined) < 24*time.Hour {
			if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID)+":chat:"+chatID,
				abuse.Rule{Name: "group:min", Window: time.Minute, Limit: st.Limits.GroupMessagesPerMinute}); err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			} else if !dec.Allowed {
				s.trust.RecordViolation(ctx, c.UserID, c.DeviceID, "rate_limited_message")
				writeLimit(w, dec, "too many messages in this group")
				return
			}
		}
	}
	sendClaims := delivery.Claims{UserID: c.UserID, DeviceID: c.DeviceID}
	sendReq := delivery.SendRequest{ClientMsgID: req.ClientMsgID, Type: req.Type, Payload: req.Payload, ReplyTo: req.ReplyTo}
	var res delivery.SendResult
	if req.Type == "mls_commit" {
		// A commit mutates group state for everybody at once. Serialize commits
		// per chat so the server gives them one order instead of letting two
		// same-epoch commits interleave; the payload stays opaque and E2EE is
		// untouched. See mls_commit.go for the exact guarantees.
		res, err = s.sendMLSCommitSerialized(ctx, sendClaims, chatID, sendReq)
	} else {
		res, err = s.delivery.Send(ctx, sendClaims, chatID, sendReq)
	}
	if err != nil {
		switch {
		case err == delivery.ErrForbidden:
			writeError(w, http.StatusForbidden, "forbidden", "not a member")
		case err == errMLSCommitConflict:
			// The commit was not applied at all. Retrying with the same
			// client_msg_id is safe and idempotent.
			writeError(w, http.StatusConflict, "mls_commit_conflict",
				"another commit for this chat is being applied; retry with the same client_msg_id")
		case err == errGroupBootstrapPending:
			// The direct chat has no group yet and this sender is not its
			// creator. Nothing was stored; wait for the creator's Welcome.
			writeError(w, http.StatusConflict, "group_bootstrap_pending",
				"the chat creator must send the first MLS commit; wait for the Welcome before committing")
		case err == delivery.ErrValidation:
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		default:
			slog.Error("send message failed", "err", err.Error())
			writeError(w, http.StatusInternalServerError, "internal", "could not persist message")
		}
		return
	}
	status := http.StatusCreated
	if res.Duplicate {
		status = http.StatusOK
	} else {
		s.notifyMessagePush(chatID, res.MessageID, c.DeviceID)
	}
	writeJSON(w, status, map[string]any{
		"message_id": res.MessageID, "chat_seq": res.ChatSeq, "created_at": res.CreatedAt,
		"duplicate": res.Duplicate,
	})
}

func (s *Server) Sync(w http.ResponseWriter, r *http.Request, c session.Claims) {
	since, _ := parseInt64(r.URL.Query().Get("since_seq"))
	events, head, err := s.delivery.Sync(r.Context(), delivery.Claims{UserID: c.UserID, DeviceID: c.DeviceID}, since, 500)
	if err != nil {
		writeError(w, http.StatusConflict, "sync_gap", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"events": events, "head_seq": head})
}

func (s *Server) Ack(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Seq int64 `json:"seq"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ctx := r.Context()

	// The engine records delivery_state and queues chat.delivered for the
	// other devices in the same transaction. Nothing to fan out here.
	_, err := s.delivery.AckWithReceipts(ctx,
		delivery.Claims{UserID: c.UserID, DeviceID: c.DeviceID}, req.Seq)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "ack failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// fanOutChatEvent queues one event for every live device in the chat except
// the one that caused it.
func (s *Server) fanOutChatEvent(ctx context.Context, tx pgx.Tx, chatID, exceptDevice, typ string, payload []byte) error {
	rows, err := tx.Query(ctx, `
		SELECT d.id FROM devices d
		JOIN chat_members cm ON cm.user_id = d.user_id AND cm.chat_id = $1 AND cm.left_at IS NULL
		WHERE d.revoked_at IS NULL AND d.id <> $2`, chatID, exceptDevice)
	if err != nil {
		return err
	}
	var devices []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		devices = append(devices, id)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	for _, deviceID := range devices {
		seq, err := s.delivery.Store().BumpDeviceSeq(ctx, tx, deviceID)
		if err != nil {
			return err
		}
		if err := s.delivery.Store().InsertOutbox(ctx, tx, deviceID, seq, delivery.NewULID(),
			typ, chatID, 0, payload); err != nil {
			return err
		}
	}
	return nil
}

func (s *Server) ReadReceipt(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member")
		return
	}
	var req struct {
		Seq int64 `json:"seq"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Seq <= 0 {
		writeError(w, http.StatusBadRequest, "invalid_request", "seq is required")
		return
	}
	ctx := r.Context()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// The read cursor may never run ahead of the chat's own head. Without this
	// clamp a client bug — or a crafted body — could mark messages that do not
	// exist as read: the unread badge would stay at zero forever and the other
	// side would get a "read" receipt for a message it never sent. The head is
	// read in the same transaction as the marker so no unclamped value can be
	// written, and a cursor that is already ahead (legacy rows) stays there:
	// receipts are monotonic and are never moved backwards.
	var chatHead int64
	if err := tx.QueryRow(ctx, `
		SELECT c.last_seq FROM chats c
		JOIN chat_members cm ON cm.chat_id = c.id AND cm.user_id = $2 AND cm.left_at IS NULL
		WHERE c.id = $1 AND c.deleted_at IS NULL`, chatID, c.UserID).Scan(&chatHead); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member")
		return
	}
	seq := req.Seq
	if seq > chatHead {
		seq = chatHead
	}

	// GREATEST keeps a late receipt for an older message from moving the
	// marker backwards: receipts arrive out of order when two devices race.
	var last int64
	if err := tx.QueryRow(ctx, `
		INSERT INTO read_state (user_id, chat_id, last_read_seq)
		VALUES ($1, $2, $3)
		ON CONFLICT (user_id, chat_id) DO UPDATE
		SET last_read_seq = GREATEST(read_state.last_read_seq, EXCLUDED.last_read_seq), updated_at = now()
		RETURNING last_read_seq`, c.UserID, chatID, seq).Scan(&last); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	// Reading implies delivery: a device cannot open a message it never got.
	// Advancing both markers in the same transaction keeps the two ticks from
	// disagreeing when a client sends a read receipt without a separate ACK.
	if _, err := tx.Exec(ctx, `
		INSERT INTO delivery_state (chat_id, user_id, delivered_seq, updated_at)
		VALUES ($1, $2, $3, now())
		ON CONFLICT (chat_id, user_id) DO UPDATE
		SET delivered_seq = GREATEST(delivery_state.delivered_seq, EXCLUDED.delivered_seq),
		    updated_at = now()`, chatID, c.UserID, last); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	// Tell the other devices in the chat. The reader's own devices are
	// included on purpose: reading on the phone has to clear the badge on the
	// tablet, and that is the same event.
	payload, _ := json.Marshal(map[string]any{
		"chat_id": chatID,
		"user_id": c.UserID,
		"seq":     last,
		"read_at": time.Now().UTC().Format(time.RFC3339),
	})
	if err := s.fanOutChatEvent(ctx, tx, chatID, c.DeviceID, "chat.read", payload); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"status": "ok", "last_read_seq": last})
}

// --- contacts / blocks -----------------------------------------------------

func (s *Server) AddContact(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		UserID string `json:"user_id"`
		Alias  string `json:"alias"`
	}
	if err := decodeJSON(r, &req); err != nil || req.UserID == "" || req.UserID == c.UserID {
		writeError(w, http.StatusBadRequest, "invalid_request", "user_id is required")
		return
	}
	ctx := r.Context()
	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	if st.Level == trust.LevelBlocked {
		writeError(w, http.StatusForbidden, "account_blocked", "this account cannot add contacts")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "contact:day", Window: 24 * time.Hour, Limit: st.Limits.ContactsPerDay}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		s.trust.RecordViolation(ctx, c.UserID, c.DeviceID, "rate_limited_contact")
		writeLimit(w, dec, "too many new contacts today")
		return
	}
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO contacts (owner_id, user_id, alias) VALUES ($1, $2, nullif($3, ''))
		ON CONFLICT (owner_id, user_id) DO UPDATE SET alias = EXCLUDED.alias`,
		c.UserID, req.UserID, req.Alias); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) ListContacts(w http.ResponseWriter, r *http.Request, c session.Claims) {
	rows, err := s.pool.Query(r.Context(), `
		SELECT u.id, coalesce(u.username, ''), u.display_name, coalesce(u.bio, ''), coalesce(ct.alias, ''),
		       u.avatar_media_id
		FROM contacts ct JOIN users u ON u.id = ct.user_id
		WHERE ct.owner_id = $1 ORDER BY ct.created_at DESC`, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	type contact struct {
		User
		Alias string `json:"alias,omitempty"`
	}
	out := []contact{}
	for rows.Next() {
		var x contact
		var avatar *string
		if err := rows.Scan(&x.ID, &x.Username, &x.DisplayName, &x.Bio, &x.Alias, &avatar); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		x.AvatarURL = avatarPath(avatar)
		out = append(out, x)
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) DeleteContact(w http.ResponseWriter, r *http.Request, c session.Claims) {
	_, err := s.pool.Exec(r.Context(), `DELETE FROM contacts WHERE owner_id = $1 AND user_id = $2`,
		c.UserID, r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) BlockUser(w http.ResponseWriter, r *http.Request, c session.Claims) {
	userID := r.PathValue("id")
	if userID == c.UserID {
		writeError(w, http.StatusBadRequest, "invalid_request", "cannot block yourself")
		return
	}
	if userID == SystemUserID {
		writeError(w, http.StatusForbidden, "system_account", "the official account cannot be blocked")
		return
	}
	if _, err := s.pool.Exec(r.Context(), `
		INSERT INTO blocks (owner_id, user_id) VALUES ($1, $2) ON CONFLICT DO NOTHING`,
		c.UserID, userID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "blocked"})
}

func (s *Server) UnblockUser(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if _, err := s.pool.Exec(r.Context(), `
		DELETE FROM blocks WHERE owner_id = $1 AND user_id = $2`, c.UserID, r.PathValue("id")); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "unblocked"})
}

func (s *Server) membership(r *http.Request, chatID, userID string) (string, error) {
	var role string
	err := s.pool.QueryRow(r.Context(), `
		SELECT role FROM chat_members WHERE chat_id = $1 AND user_id = $2 AND left_at IS NULL`,
		chatID, userID).Scan(&role)
	if err != nil {
		return "", err
	}
	return role, nil
}

func (s *Server) isBlockedEither(ctx context.Context, a, b string) (bool, error) {
	var n int
	err := s.pool.QueryRow(ctx, `
		SELECT count(*) FROM blocks WHERE (owner_id = $1 AND user_id = $2) OR (owner_id = $2 AND user_id = $1)`,
		a, b).Scan(&n)
	return n > 0, err
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

func parsePositive(s string) (int64, error) {
	var n int64
	_, err := fmt.Sscanf(s, "%d", &n)
	if err != nil || n <= 0 {
		return 0, ErrInvalid
	}
	return n, nil
}

func parseInt64(s string) (int64, error) {
	var n int64
	_, err := fmt.Sscanf(s, "%d", &n)
	return n, err
}
