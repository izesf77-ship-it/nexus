package mvp

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

type Chat struct {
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

	var chatID string
	err = s.pool.QueryRow(ctx, `
		SELECT c.id FROM chats c
		WHERE c.type = 'direct' AND c.deleted_at IS NULL
		  AND (SELECT count(*) FROM chat_members m WHERE m.chat_id = c.id AND m.left_at IS NULL) = 2
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $1)
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $2)
		LIMIT 1`, c.UserID, req.PeerID).Scan(&chatID)
	if isNoRows(err) {
		chatID = newULID()
		tx, err := s.pool.Begin(ctx)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO chats (id, type, created_by, encryption) VALUES ($1, 'direct', $2, 'mls')`,
			chatID, c.UserID); err != nil {
			_ = tx.Rollback(ctx)
			writeError(w, http.StatusInternalServerError, "internal", "chat")
			return
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO chat_members (chat_id, user_id, role) VALUES ($1, $2, 'member'), ($1, $3, 'member')`,
			chatID, c.UserID, req.PeerID); err != nil {
			_ = tx.Rollback(ctx)
			writeError(w, http.StatusInternalServerError, "internal", "members")
			return
		}
		if err := tx.Commit(ctx); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "commit")
			return
		}
	} else if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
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
		SELECT c.id, c.type, coalesce(c.title, ''), c.last_seq, c.created_at,
		       coalesce(rs.last_read_seq, 0),
		       lm.id, lm.chat_seq, lm.sender_id, lm.sender_device_id, lm.client_msg_id,
		       lm.type, lm.payload, lm.reply_to, lm.created_at,
		       (SELECT count(*) FROM messages m2
		        WHERE m2.chat_id = c.id AND m2.chat_seq > coalesce(rs.last_read_seq, 0)
		          AND m2.deleted_at IS NULL AND m2.sender_id <> $1) AS unread
		FROM chats c
		JOIN chat_members cm ON cm.chat_id = c.id AND cm.user_id = $1 AND cm.left_at IS NULL
		LEFT JOIN read_state rs ON rs.chat_id = c.id AND rs.user_id = $1
		LEFT JOIN LATERAL (
			SELECT * FROM messages m
			WHERE m.chat_id = c.id AND m.deleted_at IS NULL
			ORDER BY m.chat_seq DESC LIMIT 1
		) lm ON true
		WHERE c.deleted_at IS NULL
		ORDER BY coalesce(lm.created_at, c.created_at) DESC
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
		if err := rows.Scan(&chat.ID, &chat.Type, &chat.Title, &chat.LastSeq, &created, &lastRead,
			&lmID, &lmSeq, &lmSender, &lmDevice, &lmClient, &lmType, &lmPayload, &lmReply, &lmCreated,
			&chat.UnreadCount); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "scan")
			return
		}
		chat.CreatedAt = created.UTC().Format(time.RFC3339)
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
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) loadChat(ctx context.Context, chatID, userID string) (Chat, error) {
	var chat Chat
	var created time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT c.id, c.type, coalesce(c.title, ''), c.last_seq, c.created_at
		FROM chats c JOIN chat_members cm ON cm.chat_id = c.id
		WHERE c.id = $1 AND cm.user_id = $2 AND cm.left_at IS NULL`, chatID, userID).
		Scan(&chat.ID, &chat.Type, &chat.Title, &chat.LastSeq, &created)
	if err != nil {
		return chat, err
	}
	chat.CreatedAt = created.UTC().Format(time.RFC3339)
	if chat.Type == "direct" || chat.Type == "system" {
		chat.Peer = s.peerOfID(chatID, userID)
	}
	chat.Official = chat.Type == "system"
	return chat, nil
}

func (s *Server) peerOf(r *http.Request, chatID, userID string) *User {
	return s.peerOfID(chatID, userID)
}

func (s *Server) peerOfID(chatID, userID string) *User {
	var u User
	err := s.pool.QueryRow(context.Background(), `
		SELECT u.id, coalesce(u.username, ''), u.display_name, coalesce(u.bio, ''), u.verified
		FROM chat_members cm JOIN users u ON u.id = cm.user_id
		WHERE cm.chat_id = $1 AND cm.user_id <> $2 AND cm.left_at IS NULL LIMIT 1`, chatID, userID).
		Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio, &u.Official)
	if err != nil {
		return nil
	}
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
	writeJSON(w, http.StatusOK, map[string]any{"messages": out, "has_more": len(out) == limit})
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
	res, err := s.delivery.Send(ctx, delivery.Claims{UserID: c.UserID, DeviceID: c.DeviceID},
		chatID, delivery.SendRequest{ClientMsgID: req.ClientMsgID, Type: req.Type, Payload: req.Payload, ReplyTo: req.ReplyTo})
	if err != nil {
		switch {
		case err == delivery.ErrForbidden:
			writeError(w, http.StatusForbidden, "forbidden", "not a member")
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
	if err := s.delivery.Ack(r.Context(), delivery.Claims{UserID: c.UserID, DeviceID: c.DeviceID}, req.Seq); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "ack failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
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
	if _, err := s.pool.Exec(r.Context(), `
		INSERT INTO read_state (user_id, chat_id, last_read_seq)
		VALUES ($1, $2, $3)
		ON CONFLICT (user_id, chat_id) DO UPDATE
		SET last_read_seq = GREATEST(read_state.last_read_seq, EXCLUDED.last_read_seq), updated_at = now()`,
		c.UserID, chatID, req.Seq); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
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
		SELECT u.id, coalesce(u.username, ''), u.display_name, coalesce(u.bio, ''), coalesce(ct.alias, '')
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
		if err := rows.Scan(&x.ID, &x.Username, &x.DisplayName, &x.Bio, &x.Alias); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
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
