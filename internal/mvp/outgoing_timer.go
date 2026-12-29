package mvp

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"time"

	"github.com/nexusgram/nexus/internal/session"
)

// OutgoingTimer can only change the authenticated author's future messages.
// Disabling a timer does not resurrect old messages or extend their deadlines.
func (s *Server) OutgoingTimer(w http.ResponseWriter, r *http.Request, c session.Claims) {
	w.Header().Set("Cache-Control", "private, no-store")
	chatID := r.PathValue("id")
	ctx := r.Context()
	var days int
	err := s.pool.QueryRow(ctx, `
		SELECT COALESCE(p.days,0) FROM chat_members m
		JOIN chats ch ON ch.id=m.chat_id
		LEFT JOIN nexus_outgoing_policy p USING(chat_id,user_id)
		WHERE m.chat_id=$1 AND m.user_id=$2 AND m.left_at IS NULL
		  AND ch.deleted_at IS NULL AND ch.type IN ('direct','group')`, chatID, c.UserID).Scan(&days)
	if isNoRows(err) {
		writeError(w, 403, "forbidden", "chat unavailable")
		return
	}
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	if r.Method == http.MethodPut {
		var req struct {
			Days *int `json:"days"`
		}
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128))
		dec.DisallowUnknownFields()
		if dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF || req.Days == nil {
			writeError(w, 400, "invalid_timer", "days required")
			return
		}
		days = *req.Days
		switch days {
		case 0:
			_, err = s.pool.Exec(ctx, "DELETE FROM nexus_outgoing_policy WHERE chat_id=$1 AND user_id=$2", chatID, c.UserID)
		case 1, 7, 30:
			_, err = s.pool.Exec(ctx, `
				INSERT INTO nexus_outgoing_policy(chat_id,user_id,days) VALUES ($1,$2,$3)
				ON CONFLICT (chat_id,user_id) DO UPDATE SET days=EXCLUDED.days`, chatID, c.UserID, days)
		default:
			writeError(w, 400, "invalid_timer", "unsupported interval")
			return
		}
		if err != nil {
			writeError(w, 500, "internal", "storage")
			return
		}
	}
	writeJSON(w, http.StatusOK, map[string]int{"days": days})
}

// Expiry is the same soft deletion as the existing manual delete action.
// Notify all devices, including the sender, atomically with the tombstone.
func (s *Server) expireNext(ctx context.Context) (bool, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var mid string
	err = tx.QueryRow(ctx, `
		DELETE FROM nexus_message_expiry WHERE message_id=(
		  SELECT message_id FROM nexus_message_expiry WHERE due_at<=now()
		  ORDER BY due_at,message_id LIMIT 1 FOR UPDATE SKIP LOCKED
		) RETURNING message_id`).Scan(&mid)
	if isNoRows(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var chatID string
	var at time.Time
	err = tx.QueryRow(ctx, `
		UPDATE messages SET deleted_at=now() WHERE id=$1 AND type='mls_application'
		AND deleted_at IS NULL RETURNING chat_id,deleted_at`, mid).Scan(&chatID, &at)
	if err == nil {
		data, _ := json.Marshal(map[string]string{"chat_id": chatID, "message_id": mid, "deleted_at": at.UTC().Format(time.RFC3339)})
		if err := s.fanOutChatEvent(ctx, tx, chatID, "", "message.deleted", data); err != nil {
			return false, err
		}
	} else if !isNoRows(err) {
		return false, err
	}
	return true, tx.Commit(ctx)
}
