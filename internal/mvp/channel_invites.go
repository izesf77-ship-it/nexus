package mvp

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"net/http"
	"strings"

	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/session"
)

func (s *Server) ChannelInvite(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	id := r.PathValue("id")
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var allowed bool
	err = tx.QueryRow(ctx, `SELECT owner_id=$2 AND is_private FROM feed_channels WHERE id=$1 FOR UPDATE`, id, c.UserID).Scan(&allowed)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		writeError(w, 500, "internal", "storage")
		return
	}
	if !allowed {
		writeError(w, 403, "channel_forbidden", "only private channel owners can manage invitations")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	if r.Method == http.MethodDelete {
		if _, err = tx.Exec(ctx, `DELETE FROM feed_channel_invites WHERE channel_id=$1`, id); err != nil || tx.Commit(ctx) != nil {
			writeError(w, 500, "internal", "storage")
			return
		}
		w.WriteHeader(http.StatusNoContent)
		return
	}
	var raw [24]byte
	if _, err = rand.Read(raw[:]); err != nil {
		writeError(w, 500, "internal", "invitation")
		return
	}
	code := base64.RawURLEncoding.EncodeToString(raw[:])
	hash := sha256.Sum256([]byte(code))
	_, err = tx.Exec(ctx, `INSERT INTO feed_channel_invites(channel_id,issued_by,code_hash,expires_at)
 VALUES($1,$2,$3,now()+interval '24 hours')
 ON CONFLICT(channel_id) DO UPDATE SET code_hash=EXCLUDED.code_hash,issued_by=EXCLUDED.issued_by,expires_at=EXCLUDED.expires_at`, id, c.UserID, hash[:])
	if err != nil || tx.Commit(ctx) != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	writeJSON(w, 201, map[string]string{"code": code})
}

func (s *Server) JoinPrivateChannel(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var in struct {
		Code string `json:"code"`
	}
	if err := decodeJSON(r, &in); err != nil {
		writeError(w, 400, "invalid_request", "invitation required")
		return
	}
	hash := sha256.Sum256([]byte(strings.TrimSpace(in.Code)))
	var id string
	// Consume and subscribe in one statement. Retrying as a current member
	// cannot use up the invitation intended for a different account.
	err := s.pool.QueryRow(r.Context(), `WITH consumed AS (
 DELETE FROM feed_channel_invites i USING feed_channels f
 WHERE i.channel_id=f.id AND f.is_private AND f.owner_id=i.issued_by
 AND i.code_hash=$1 AND i.expires_at>now() AND f.owner_id<>$2
 AND NOT EXISTS(SELECT 1 FROM feed_follows WHERE follower_id=$2 AND target_type='channel' AND target_id=f.id)
 AND NOT EXISTS(SELECT 1 FROM blocks WHERE (owner_id=f.owner_id AND user_id=$2) OR (owner_id=$2 AND user_id=f.owner_id))
 RETURNING i.channel_id)
 INSERT INTO feed_follows(follower_id,target_type,target_id)
 SELECT $2,'channel',channel_id FROM consumed ON CONFLICT DO NOTHING RETURNING target_id`, hash[:], c.UserID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		writeError(w, 404, "invalid_invite", "invitation unavailable")
		return
	}
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	s.writeChannelProfile(w, r, c, id, 200)
}
