package mvp

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

// A group is a normal MLS group: the server only keeps the roster and the
// envelopes. Everything below therefore manipulates membership rows and lets
// the client drive the cryptographic state. The server never learns who is in
// which epoch, only who is allowed to fetch ciphertext.
const (
	maxGroupMembers = 32
	groupTitleMax   = 64
)

// ChatMember is one row of the roster. DeviceIDs exist for one reason: an MLS
// leaf is identified by the device identity, so a client that wants to remove
// somebody must be able to map a user to the leaves that belong to them.
type ChatMember struct {
	UserID      string   `json:"user_id"`
	Username    string   `json:"username"`
	DisplayName string   `json:"display_name"`
	AvatarURL   string   `json:"avatar_url,omitempty"`
	Role        string   `json:"role"`
	JoinedAt    string   `json:"joined_at"`
	DeviceIDs   []string `json:"device_ids,omitempty"`
	Verified    bool     `json:"verified,omitempty"`
}

func validGroupTitle(title string) bool {
	n := utf8.RuneCountInString(title)
	return n >= 1 && n <= groupTitleMax
}

// CreateGroup makes the chat row and the roster in one transaction. The MLS
// group itself is built by the creator's device afterwards, one commit per
// invitee: the server cannot add members to a group it cannot read.
func (s *Server) CreateGroup(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Title     string   `json:"title"`
		MemberIDs []string `json:"member_ids"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	title := strings.TrimSpace(req.Title)
	if !validGroupTitle(title) {
		writeError(w, http.StatusBadRequest, "invalid_title", "title must be 1..64 characters")
		return
	}
	ctx := r.Context()

	// Deduplicate, drop the creator and the service account. A person who is
	// already in the list twice would otherwise get two roster rows and one
	// leaf, and the count would lie.
	seen := map[string]bool{c.UserID: true, SystemUserID: true}
	members := make([]string, 0, len(req.MemberIDs))
	for _, id := range req.MemberIDs {
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		members = append(members, id)
	}
	if len(members)+1 > maxGroupMembers {
		writeError(w, http.StatusBadRequest, "too_many_members",
			"a group can hold at most 32 people")
		return
	}
	for _, id := range members {
		if _, err := s.loadUser(ctx, id); err != nil {
			writeError(w, http.StatusNotFound, "not_found", "member not found")
			return
		}
		blocked, err := s.isBlockedEither(ctx, c.UserID, id)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if blocked {
			writeError(w, http.StatusForbidden, "blocked", "one of the invitees is blocked")
			return
		}
	}

	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	if st.Level == trust.LevelBlocked {
		writeError(w, http.StatusForbidden, "account_blocked", "this account cannot create groups")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "group:day", Window: 24 * time.Hour, Limit: st.Limits.NewChatsPerDay}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		s.trust.RecordViolation(ctx, c.UserID, c.DeviceID, "rate_limited_group")
		writeLimit(w, dec, "too many new groups today")
		return
	}

	chatID := newULID()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		INSERT INTO chats (id, type, title, created_by, encryption)
		VALUES ($1, 'group', $2, $3, 'mls')`, chatID, title, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "chat")
		return
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO chat_members (chat_id, user_id, role) VALUES ($1, $2, 'owner')`,
		chatID, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "members")
		return
	}
	for _, id := range members {
		if _, err := tx.Exec(ctx, `
			INSERT INTO chat_members (chat_id, user_id, role, invited_by)
			VALUES ($1, $2, 'member', $3)`, chatID, id, c.UserID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "members")
			return
		}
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
	writeJSON(w, http.StatusCreated, chat)
}

// ChatMembers lists the roster with the device identities a client needs to
// build a removal commit.
func (s *Server) ChatMembers(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	rows, err := s.pool.Query(r.Context(), `
		SELECT u.id, coalesce(u.username, ''), u.display_name, u.avatar_media_id,
		       u.verified, cm.role, cm.joined_at,
		       coalesce(array_agg(d.id ORDER BY d.created_at)
		                FILTER (WHERE d.id IS NOT NULL AND d.revoked_at IS NULL), '{}')
		FROM chat_members cm
		JOIN users u ON u.id = cm.user_id
		LEFT JOIN devices d ON d.user_id = u.id
		WHERE cm.chat_id = $1 AND cm.left_at IS NULL
		GROUP BY u.id, u.username, u.display_name, u.avatar_media_id, u.verified,
		         cm.role, cm.joined_at
		ORDER BY CASE cm.role WHEN 'owner' THEN 0 WHEN 'admin' THEN 1 ELSE 2 END, cm.joined_at`,
		chatID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()

	data := make([]ChatMember, 0, 8)
	for rows.Next() {
		var m ChatMember
		var avatar *string
		var joined time.Time
		if err := rows.Scan(&m.UserID, &m.Username, &m.DisplayName, &avatar,
			&m.Verified, &m.Role, &joined, &m.DeviceIDs); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		m.AvatarURL = avatarPath(avatar)
		m.JoinedAt = joined.UTC().Format(time.RFC3339)
		data = append(data, m)
	}
	if rows.Err() != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"data": data})
}

// AddChatMember puts a person on the roster and carries the MLS welcome that
// lets their device join. Both arrive in one request: a roster row without a
// welcome is a member who sees a chat they cannot read.
func (s *Server) AddChatMember(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if !s.canChangeRoster(w, r, chatID, c.UserID) {
		return
	}

	role, err := s.membership(r, chatID, c.UserID)
	if err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	// The type is checked before the role so a direct chat answers "this is not
	// a group" instead of pretending the caller lacks permission.
	var chatType string
	if err := s.pool.QueryRow(r.Context(), `SELECT type FROM chats WHERE id = $1 AND deleted_at IS NULL`,
		chatID).Scan(&chatType); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "chat not found")
		return
	}
	if chatType != "group" {
		writeError(w, http.StatusBadRequest, "not_a_group", "members can only be added to a group")
		return
	}
	if role != "owner" && role != "admin" {
		writeError(w, http.StatusForbidden, "forbidden", "only the owner can add members")
		return
	}
	var req struct {
		UserID  string `json:"user_id"`
		Commit  string `json:"commit"`
		Welcome string `json:"welcome"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.UserID == "" || req.UserID == c.UserID || req.UserID == SystemUserID {
		writeError(w, http.StatusBadRequest, "invalid_request", "user_id must be another person")
		return
	}
	ctx := r.Context()

	if _, err := s.loadUser(ctx, req.UserID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	blocked, err := s.isBlockedEither(ctx, c.UserID, req.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if blocked {
		writeError(w, http.StatusForbidden, "blocked", "this person is blocked")
		return
	}
	var count int
	if err := s.pool.QueryRow(ctx, `
		SELECT count(*) FROM chat_members WHERE chat_id = $1 AND left_at IS NULL`,
		chatID).Scan(&count); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if count >= maxGroupMembers {
		writeError(w, http.StatusConflict, "too_many_members", "the group is full")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// Re-adding somebody who left earlier is a reactivation, not a second row:
	// the primary key is (chat_id, user_id) and a duplicate insert would fail.
	tag, err := tx.Exec(ctx, `
		UPDATE chat_members SET left_at = NULL, joined_at = now(), invited_by = $3, role = 'member'
		WHERE chat_id = $1 AND user_id = $2 AND left_at IS NOT NULL`,
		chatID, req.UserID, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "members")
		return
	}
	if tag.RowsAffected() == 0 {
		var exists bool
		if err := tx.QueryRow(ctx, `
			SELECT EXISTS(SELECT 1 FROM chat_members WHERE chat_id = $1 AND user_id = $2)`,
			chatID, req.UserID).Scan(&exists); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if exists {
			writeError(w, http.StatusConflict, "already_member", "this person is already in the group")
			return
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO chat_members (chat_id, user_id, role, invited_by)
			VALUES ($1, $2, 'member', $3)`, chatID, req.UserID, c.UserID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "members")
			return
		}
	}
	payload, _ := json.Marshal(map[string]string{"chat_id": chatID, "user_id": req.UserID, "action": "added"})
	if err := s.fanOutChatEvent(ctx, tx, chatID, c.DeviceID, "chat.members", payload); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}

	// The roster row exists, so the new device will receive this commit. The
	// sender is the caller's device: MLS commits must come from a member, and
	// the server cannot mint one.
	if req.Commit != "" {
		env, _ := json.Marshal(map[string]string{"commit": req.Commit, "welcome": req.Welcome})
		if _, err := s.delivery.Send(ctx, delivery.Claims{UserID: c.UserID, DeviceID: c.DeviceID}, chatID, delivery.SendRequest{
			ClientMsgID: uuid.NewString(), Type: "mls_commit", Payload: env,
		}); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "could not deliver the commit")
			return
		}
	}

	chat, err := s.loadChat(ctx, chatID, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "load chat")
		return
	}
	writeJSON(w, http.StatusOK, chat)
}

// RemoveChatMember removes somebody else, or lets the caller leave. The MLS
// removal commit is optional because it can only be built by a device that is
// in the group; when it is present the remaining members drop the leaves, when
// it is absent the server still cuts access by closing the roster row.
func (s *Server) RemoveChatMember(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if !s.canChangeRoster(w, r, chatID, c.UserID) {
		return
	}

	target := r.PathValue("user_id")
	role, err := s.membership(r, chatID, c.UserID)
	if err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	self := target == c.UserID
	if !self && role != "owner" && role != "admin" {
		writeError(w, http.StatusForbidden, "forbidden", "only the owner can remove members")
		return
	}
	var req struct {
		Commit string `json:"commit"`
	}
	// A body is optional: leaving a direct chat has no commit at all.
	if r.ContentLength > 0 {
		if err := decodeJSON(r, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
	}
	ctx := r.Context()
	if err := s.removeMember(ctx, chatID, target, c, req.Commit); err != nil {
		switch {
		case errors.Is(err, errNotMember):
			writeError(w, http.StatusNotFound, "not_found", "this person is not in the group")
		case errors.Is(err, errOwnerMustStay):
			writeError(w, http.StatusConflict, "owner_must_transfer",
				"the owner has to hand the group over before leaving")
		default:
			writeError(w, http.StatusInternalServerError, "internal", "storage")
		}
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

var (
	errNotMember     = errors.New("not a member")
	errOwnerMustStay = errors.New("owner must transfer")
	errChatNotAGroup = errors.New("not a group")
)

// removeMember is shared by "remove somebody" and "leave": both close a roster
// row, hand the group over when the owner leaves, and bury a group that has
// nobody left.
func (s *Server) removeMember(ctx context.Context, chatID, target string, c session.Claims, commit string) error {
	// The commit goes out first: delivery checks that the sender is still a
	// member, and after the roster row closes a self-removal would be rejected.
	// A commit without a roster change is recoverable by retrying; a roster
	// change without a commit leaves a ghost leaf in everybody's group.
	var chatType string
	if err := s.pool.QueryRow(ctx, `SELECT type FROM chats WHERE id = $1`, chatID).Scan(&chatType); err != nil {
		return err
	}
	if commit != "" && chatType == "group" {
		env, _ := json.Marshal(map[string]string{"commit": commit})
		if _, err := s.delivery.Send(ctx, delivery.Claims{UserID: c.UserID, DeviceID: c.DeviceID},
			chatID, delivery.SendRequest{
				ClientMsgID: uuid.NewString(), Type: "mls_commit", Payload: env,
			}); err != nil {
			return err
		}
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var role string
	err = tx.QueryRow(ctx, `
		SELECT cm.role FROM chats c
		JOIN chat_members cm ON cm.chat_id = c.id AND cm.user_id = $2
		WHERE c.id = $1 AND c.deleted_at IS NULL AND cm.left_at IS NULL`,
		chatID, target).Scan(&role)
	if errors.Is(err, pgx.ErrNoRows) {
		return errNotMember
	}
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `
		UPDATE chat_members SET left_at = now() WHERE chat_id = $1 AND user_id = $2`,
		chatID, target); err != nil {
		return err
	}

	// The owner cannot walk away from a group that still has people in it:
	// somebody has to be able to rename it and add members. The oldest remaining
	// member inherits, which is deterministic and needs no UI.
	if role == "owner" {
		var heir string
		err := tx.QueryRow(ctx, `
			SELECT user_id FROM chat_members
			WHERE chat_id = $1 AND left_at IS NULL
			ORDER BY joined_at, user_id LIMIT 1`, chatID).Scan(&heir)
		switch {
		case err == nil:
			if _, err := tx.Exec(ctx, `
				UPDATE chat_members SET role = 'owner' WHERE chat_id = $1 AND user_id = $2`,
				chatID, heir); err != nil {
				return err
			}
		case errors.Is(err, pgx.ErrNoRows):
			if _, err := tx.Exec(ctx, `UPDATE chats SET deleted_at = now() WHERE id = $1`,
				chatID); err != nil {
				return err
			}
		default:
			return err
		}
	}

	payload, _ := json.Marshal(map[string]string{"chat_id": chatID, "user_id": target, "action": "removed"})
	if err := s.fanOutChatEvent(ctx, tx, chatID, c.DeviceID, "chat.members", payload); err != nil {
		return err
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}

	return nil
}

// DeleteChat is "удалить чат": for a direct conversation it closes the caller's
// roster row and the chat disappears from their list; for a group it is the
// same as leaving.
func (s *Server) DeleteChat(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if !s.canChangeRoster(w, r, chatID, c.UserID) {
		return
	}

	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	var req struct {
		Commit string `json:"commit"`
	}
	if r.ContentLength > 0 {
		if err := decodeJSON(r, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
	}
	ctx := r.Context()
	var chatType string
	if err := s.pool.QueryRow(ctx, `SELECT type FROM chats WHERE id = $1`, chatID).Scan(&chatType); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "chat not found")
		return
	}
	if chatType == "system" {
		writeError(w, http.StatusForbidden, "system_chat_readonly", "the NEXUS chat cannot be deleted")
		return
	}
	if err := s.removeMember(ctx, chatID, c.UserID, c, req.Commit); err != nil {
		if errors.Is(err, errNotMember) {
			writeError(w, http.StatusNotFound, "not_found", "not a member")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
