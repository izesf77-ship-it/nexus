package mvp

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/session"
)

// Messages are end-to-end encrypted, so the server can edit a message without
// reading it: the client sends a freshly encrypted envelope for the same row.
// The old ciphertext is replaced, which is why the operation is limited to the
// author and to an application message — rewriting a commit would corrupt the
// group state.
func (s *Server) EditMessage(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	messageID := r.PathValue("message_id")
	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	var req struct {
		Payload json.RawMessage `json:"payload"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if len(req.Payload) == 0 || len(req.Payload) > 256*1024 {
		writeError(w, http.StatusBadRequest, "invalid_payload", "payload must be 1..262144 bytes")
		return
	}
	if !applicationEnvelope.Match(req.Payload) {
		writeError(w, http.StatusBadRequest, "invalid_payload", "expected an encrypted message envelope")
		return
	}

	ctx := r.Context()
	var senderID, typ, chatType string
	var deleted *time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT m.sender_id, m.type, c.type, m.deleted_at
		FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE m.id = $1 AND m.chat_id = $2`, messageID, chatID).
		Scan(&senderID, &typ, &chatType, &deleted)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "message not found")
		return
	}
	if chatType == "system" {
		writeError(w, http.StatusForbidden, "system_chat_readonly", "the NEXUS chat is read-only")
		return
	}
	if senderID != c.UserID {
		writeError(w, http.StatusForbidden, "forbidden", "only the author can edit this message")
		return
	}
	if deleted != nil {
		writeError(w, http.StatusConflict, "message_deleted", "a deleted message cannot be edited")
		return
	}
	if typ != "mls_application" {
		writeError(w, http.StatusBadRequest, "invalid_type", "only application messages can be edited")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		UPDATE messages
		SET payload = $1::jsonb, edited_at = now(), edit_count = edit_count + 1
		WHERE id = $2`, req.Payload, messageID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	updated, err := s.loadMessageTx(ctx, tx, messageID, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	payload, _ := json.Marshal(updated)
	if err := s.fanOutChatEvent(ctx, tx, chatID, c.DeviceID, "message.edited", payload); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, updated)
}

// DeleteMessage is a soft delete: the row stays as a tombstone so every device
// can learn that the message is gone, and so an edit racing a delete cannot
// resurrect it.
func (s *Server) DeleteMessage(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	messageID := r.PathValue("message_id")
	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	ctx := r.Context()
	var senderID, chatType string
	var deleted *time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT m.sender_id, c.type, m.deleted_at
		FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE m.id = $1 AND m.chat_id = $2`, messageID, chatID).
		Scan(&senderID, &chatType, &deleted)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "message not found")
		return
	}
	if chatType == "system" {
		writeError(w, http.StatusForbidden, "system_chat_readonly", "the NEXUS chat is read-only")
		return
	}
	if senderID != c.UserID {
		writeError(w, http.StatusForbidden, "forbidden", "only the author can delete this message")
		return
	}
	if deleted != nil {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, `UPDATE messages SET deleted_at = now() WHERE id = $1`, messageID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	payload, _ := json.Marshal(map[string]string{
		"chat_id": chatID, "message_id": messageID, "deleted_at": time.Now().UTC().Format(time.RFC3339),
	})
	if err := s.fanOutChatEvent(ctx, tx, chatID, c.DeviceID, "message.deleted", payload); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// SetReaction adds or replaces the caller's reaction to a message. One person
// has one reaction per message: pressing a second emoji moves it rather than
// stacking, which keeps the chip row readable in a private chat.
func (s *Server) SetReaction(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Emoji string `json:"emoji"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !validReaction(req.Emoji) {
		writeError(w, http.StatusBadRequest, "invalid_emoji", "emoji must be 1..8 visible characters")
		return
	}
	s.changeReaction(w, r, c, req.Emoji, false)
}

// DeleteReaction removes the caller's reaction, if any. It is idempotent: the
// UI may send it twice after a retry and the result is the same empty chip row.
func (s *Server) DeleteReaction(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.changeReaction(w, r, c, "", true)
}

func (s *Server) changeReaction(w http.ResponseWriter, r *http.Request, c session.Claims, emoji string, remove bool) {
	chatID := r.PathValue("id")
	messageID := r.PathValue("message_id")
	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	ctx := r.Context()
	var deleted *time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT deleted_at FROM messages WHERE id = $1 AND chat_id = $2`, messageID, chatID).
		Scan(&deleted)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "message not found")
		return
	}
	if deleted != nil {
		writeError(w, http.StatusConflict, "message_deleted", "cannot react to a deleted message")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	action := "set"
	// The previous emoji lets a client decrement the right chip without
	// refetching the page: "set" may be a move from ❤️ to 👍, not an addition.
	var previous string
	_ = tx.QueryRow(ctx, `
		SELECT emoji FROM message_reactions WHERE message_id = $1 AND user_id = $2`,
		messageID, c.UserID).Scan(&previous)

	if remove {
		action = "remove"
		tag, err := tx.Exec(ctx, `
			DELETE FROM message_reactions WHERE message_id = $1 AND user_id = $2`,
			messageID, c.UserID)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		// Nothing was there: no event, because there is nothing to undo. The
		// response is still the truth, so a retry looks successful.
		if tag.RowsAffected() == 0 {
			_ = tx.Commit(ctx)
			s.writeReactions(w, r, c, messageID)
			return
		}
	} else {
		if _, err := tx.Exec(ctx, `
			INSERT INTO message_reactions (message_id, user_id, emoji)
			VALUES ($1, $2, $3)
			ON CONFLICT (message_id, user_id) DO UPDATE
			SET emoji = EXCLUDED.emoji, created_at = now()`,
			messageID, c.UserID, emoji); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}

	payload, _ := json.Marshal(map[string]string{
		"chat_id": chatID, "message_id": messageID, "user_id": c.UserID,
		"emoji": emoji, "previous": previous, "action": action,
	})
	if err := s.fanOutChatEvent(ctx, tx, chatID, c.DeviceID, "message.reaction", payload); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	s.writeReactions(w, r, c, messageID)
}

func (s *Server) writeReactions(w http.ResponseWriter, r *http.Request, c session.Claims, messageID string) {
	grouped, err := s.reactionsFor(r.Context(), []string{messageID}, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	reactions := grouped[messageID]
	if reactions == nil {
		reactions = []Reaction{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"reactions": reactions})
}

// UpdateChat changes the caller's own view of a chat: pin it to the top or
// silence it until a moment. Nothing here is shared with the other member.
func (s *Server) UpdateChat(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if _, err := s.membership(r, chatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	var req struct {
		Pinned     *bool           `json:"pinned"`
		MutedUntil json.RawMessage `json:"muted_until"`
		Title      *string         `json:"title"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Pinned == nil && len(req.MutedUntil) == 0 && req.Title == nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "nothing to update")
		return
	}
	ctx := r.Context()

	// A title is shared, unlike pin and mute: only the owner or an admin may
	// change it, and only in a group.
	if req.Title != nil {
		title := strings.TrimSpace(*req.Title)
		if !validGroupTitle(title) {
			writeError(w, http.StatusBadRequest, "invalid_title", "title must be 1..64 characters")
			return
		}
		var chatType, role string
		err := s.pool.QueryRow(ctx, `
			SELECT CASE WHEN c.saved THEN 'saved' ELSE c.type END, cm.role FROM chats c
			JOIN chat_members cm ON cm.chat_id = c.id AND cm.user_id = $2
			WHERE c.id = $1 AND cm.left_at IS NULL`, chatID, c.UserID).Scan(&chatType, &role)
		if err != nil {
			writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
			return
		}
		if chatType != "group" {
			writeError(w, http.StatusBadRequest, "not_a_group", "only a group has a title")
			return
		}
		if role != "owner" && role != "admin" {
			writeError(w, http.StatusForbidden, "forbidden", "only the owner can rename the group")
			return
		}
		if _, err := s.pool.Exec(ctx, `UPDATE chats SET title = $2, updated_at = now() WHERE id = $1`,
			chatID, title); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}
	if req.Pinned != nil {
		if *req.Pinned {
			if _, err := s.pool.Exec(ctx, `
				UPDATE chat_members SET pinned_at = now()
				WHERE chat_id = $1 AND user_id = $2`, chatID, c.UserID); err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			}
		} else if _, err := s.pool.Exec(ctx, `
			UPDATE chat_members SET pinned_at = NULL
			WHERE chat_id = $1 AND user_id = $2`, chatID, c.UserID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}
	if len(req.MutedUntil) > 0 {
		if strings.TrimSpace(string(req.MutedUntil)) == "null" {
			if _, err := s.pool.Exec(ctx, `
				UPDATE chat_members SET muted_until = NULL
				WHERE chat_id = $1 AND user_id = $2`, chatID, c.UserID); err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			}
		} else {
			var raw string
			if err := json.Unmarshal(req.MutedUntil, &raw); err != nil {
				writeError(w, http.StatusBadRequest, "invalid_request", "muted_until must be RFC3339 or null")
				return
			}
			until, err := time.Parse(time.RFC3339, raw)
			if err != nil || until.Before(time.Now().Add(-time.Minute)) {
				writeError(w, http.StatusBadRequest, "invalid_request", "muted_until must be in the future")
				return
			}
			if _, err := s.pool.Exec(ctx, `
				UPDATE chat_members SET muted_until = $3
				WHERE chat_id = $1 AND user_id = $2`, chatID, c.UserID, until); err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			}
		}
	}
	chat, err := s.loadChat(ctx, chatID, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, chat)
}

// loadMessageTx reads one message inside the caller's transaction so the
// fan-out carries exactly the row that was committed.
func (s *Server) loadMessageTx(ctx context.Context, tx pgx.Tx, messageID, viewer string) (Message, error) {
	var m Message
	var created time.Time
	var edited, deleted *time.Time
	var payload []byte
	err := tx.QueryRow(ctx, `
		SELECT id, chat_id, chat_seq, sender_id, sender_device_id, client_msg_id, type, payload,
		       reply_to, created_at, edited_at, deleted_at
		FROM messages WHERE id = $1`, messageID).
		Scan(&m.ID, &m.ChatID, &m.ChatSeq, &m.SenderID, &m.SenderDeviceID, &m.ClientMsgID,
			&m.Type, &payload, &m.ReplyTo, &created, &edited, &deleted)
	if err != nil {
		return m, err
	}
	m.Payload = json.RawMessage(payload)
	m.CreatedAt = created.UTC().Format(time.RFC3339)
	if edited != nil {
		m.EditedAt = edited.UTC().Format(time.RFC3339)
	}
	if deleted != nil {
		m.DeletedAt = deleted.UTC().Format(time.RFC3339)
	}
	grouped, err := s.reactionsFor(ctx, []string{messageID}, viewer)
	if err == nil {
		m.Reactions = grouped[messageID]
	}
	return m, nil
}

// validReaction keeps the column to what a chip can render: at least one
// visible character, no whitespace, no control codes, and short enough that it
// cannot be used as a free-form message channel.
func validReaction(emoji string) bool {
	if emoji == "" || utf8.RuneCountInString(emoji) > 8 {
		return false
	}
	for _, r := range emoji {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return false
		}
	}
	return true
}
