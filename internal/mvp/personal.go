package mvp

import (
	"net/http"

	"github.com/nexusgram/nexus/internal/session"
)

// SavedMessages is a singleton MLS chat. Only the authenticated account is
// inserted, even when two devices open the shortcut for the first time.
func (s *Server) SavedMessages(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	_, err = tx.Exec(ctx, `INSERT INTO chats(id,type,title,created_by,encryption,saved)
 VALUES($1,'group','Избранное',$2,'mls',true)
 ON CONFLICT (created_by) WHERE saved DO NOTHING`, newULID(), c.UserID)
	if err != nil {
		writeError(w, 500, "internal", "saved chat")
		return
	}
	var id string
	if err = tx.QueryRow(ctx, `SELECT id FROM chats WHERE created_by=$1 AND saved`, c.UserID).Scan(&id); err != nil {
		writeError(w, 500, "internal", "saved id")
		return
	}
	_, err = tx.Exec(ctx, `INSERT INTO chat_members(chat_id,user_id,role,pinned_at) VALUES($1,$2,'owner',now())
 ON CONFLICT(chat_id,user_id) DO NOTHING`, id, c.UserID)
	if err != nil || tx.Commit(ctx) != nil {
		writeError(w, 500, "internal", "saved membership")
		return
	}
	chat, err := s.loadChat(ctx, id, c.UserID)
	if err != nil {
		writeError(w, 500, "internal", "saved chat")
		return
	}
	writeJSON(w, http.StatusOK, chat)
}

// List administered and followed channels independently of posts, discoverability or follows.
func (s *Server) MyChannels(w http.ResponseWriter, r *http.Request, c session.Claims) {
	rows, err := s.pool.Query(r.Context(), `SELECT f.id,f.handle,f.title,f.description,f.is_private,
 EXISTS(SELECT 1 FROM feed_verifications v WHERE v.subject_type='channel' AND v.subject_id=f.id AND v.revoked_at IS NULL)
 FROM feed_channels f WHERE f.owner_id=$1 OR EXISTS(
 SELECT 1 FROM feed_channel_admins a WHERE a.channel_id=f.id AND a.user_id=$1)
 OR EXISTS(SELECT 1 FROM feed_follows sub WHERE sub.target_type='channel'
 AND sub.target_id=f.id AND sub.follower_id=$1)
 ORDER BY f.created_at DESC,f.id DESC`, c.UserID)
	if err != nil {
		writeError(w, 500, "internal", "channel list")
		return
	}
	defer rows.Close()
	items := []map[string]any{}
	for rows.Next() {
		var id, handle, title, description string
		var private, verified bool
		if err := rows.Scan(&id, &handle, &title, &description, &private, &verified); err != nil {
			writeError(w, 500, "internal", "channel")
			return
		}
		items = append(items, map[string]any{"id": id, "handle": handle, "title": title, "description": description, "private": private, "verified": verified})
	}
	if rows.Err() != nil {
		writeError(w, 500, "internal", "channel list")
		return
	}
	writeJSON(w, 200, items)
}

func (s *Server) canChangeRoster(w http.ResponseWriter, r *http.Request, chatID, userID string) bool {
	var personal bool
	if err := s.pool.QueryRow(r.Context(), "SELECT EXISTS(SELECT 1 FROM chats WHERE id=$1 AND saved AND created_by=$2)", chatID, userID).Scan(&personal); err != nil {
		writeError(w, 500, "internal", "storage")
		return false
	}
	if personal {
		writeError(w, 403, "saved_chat", "saved messages has a fixed roster")
		return false
	}
	return true
}
