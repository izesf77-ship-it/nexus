package mvp

import (
	"bytes"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"time"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/session"
)

// A profile photo is small by definition: the client crops it to a square and
// downscales it before sending, so anything above a few megabytes is either a
// mistake or an attempt to fill the blob store one avatar at a time.
const (
	avatarMaxBytes  = 4 << 20
	avatarMaxPixels = 16_000_000
)

// UploadAvatar replaces the caller's photo in one request. The bytes live in
// the public media table because an avatar is public: the same unguessable id
// is what every other client fetches. The old row is retired after the swap so
// the blob store does not accumulate every photo a person ever tried.
func (s *Server) UploadAvatar(w http.ResponseWriter, r *http.Request, c session.Claims) {
	dec, err := s.abuse.Consume(r.Context(), abuse.User(c.UserID),
		abuse.Rule{Name: "avatar:hour", Window: time.Hour, Limit: 10})
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		writeLimit(w, dec, "too many photo changes, slow down")
		return
	}
	if err := r.ParseMultipartForm(1 << 20); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "multipart/form-data is required")
		return
	}
	file, _, err := r.FormFile("file")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "file field is required")
		return
	}
	defer file.Close()

	data, err := io.ReadAll(io.LimitReader(file, avatarMaxBytes+1))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "cannot read file")
		return
	}
	if len(data) > avatarMaxBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "too_large", "avatar is larger than 4 MiB")
		return
	}
	head := data
	if len(head) > 512 {
		head = head[:512]
	}
	kind, mime := sniffFeedMedia(head)
	if kind != "image" {
		writeError(w, http.StatusUnsupportedMediaType, "unsupported_media", "only JPEG and PNG are accepted")
		return
	}
	cfg, _, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
		writeError(w, http.StatusUnsupportedMediaType, "unsupported_media", "image header is not readable")
		return
	}
	if cfg.Width*cfg.Height > avatarMaxPixels {
		writeError(w, http.StatusBadRequest, "image_too_large", "image dimensions are not supported")
		return
	}

	ctx := r.Context()
	id := newULID()
	key := "avatars/" + id
	if err := s.blobs.Put(ctx, key, bytes.NewReader(data), int64(len(data))); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		_ = s.blobs.Delete(ctx, key)
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var previous *string
	if err := tx.QueryRow(ctx, `SELECT avatar_media_id FROM users WHERE id = $1 FOR UPDATE`, c.UserID).
		Scan(&previous); err != nil {
		_ = s.blobs.Delete(ctx, key)
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO feed_media (id, owner_id, kind, mime, bytes, width, height, storage_key)
		VALUES ($1, $2, 'image', $3, $4, $5, $6, $7)`,
		id, c.UserID, mime, len(data), cfg.Width, cfg.Height, key); err != nil {
		_ = s.blobs.Delete(ctx, key)
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE users SET avatar_media_id = $1, updated_at = now() WHERE id = $2`, id, c.UserID); err != nil {
		_ = s.blobs.Delete(ctx, key)
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if previous != nil && *previous != "" {
		_, _ = tx.Exec(ctx, `UPDATE feed_media SET status = 'deleted' WHERE id = $1`, *previous)
	}
	if err := tx.Commit(ctx); err != nil {
		_ = s.blobs.Delete(ctx, key)
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if previous != nil && *previous != "" {
		_ = s.blobs.Delete(ctx, "avatars/"+*previous)
	}

	u, err := s.loadUser(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, u)
}

// DeleteAvatar removes the photo. The account falls back to initials; there is
// no "empty picture" placeholder pretending to be one.
func (s *Server) DeleteAvatar(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	var previous *string
	if err := s.pool.QueryRow(ctx, `SELECT avatar_media_id FROM users WHERE id = $1`, c.UserID).
		Scan(&previous); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := s.pool.Exec(ctx, `
		UPDATE users SET avatar_media_id = NULL, updated_at = now() WHERE id = $1`, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if previous != nil && *previous != "" {
		_, _ = s.pool.Exec(ctx, `UPDATE feed_media SET status = 'deleted' WHERE id = $1`, *previous)
		_ = s.blobs.Delete(ctx, "avatars/"+*previous)
	}
	u, err := s.loadUser(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, u)
}
