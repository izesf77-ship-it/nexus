package mvp

import (
	"bytes"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"slices"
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
	s.saveAvatar(w, r, c, false)
}

func (s *Server) AddProfilePhoto(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if owner := r.Header.Get("X-Profile-Owner"); owner != "" && owner != c.UserID {
		writeError(w, 409, "account_changed", "profile changed")
		return
	}
	s.saveAvatar(w, r, c, true)
}

const profilePhotoLimit = 20

func (s *Server) saveAvatar(w http.ResponseWriter, r *http.Request, c session.Claims, gallery bool) {
	rule := abuse.Rule{Name: "avatar:hour", Window: time.Hour, Limit: 10}
	if gallery {
		rule = abuse.Rule{Name: "profile-photos:hour", Window: time.Hour, Limit: 40}
	}
	dec, err := s.abuse.Consume(r.Context(), abuse.User(c.UserID), rule)
	r.Body = http.MaxBytesReader(w, r.Body, avatarMaxBytes+(128<<10))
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
	var extra []string
	if err := tx.QueryRow(ctx, "SELECT avatar_media_id,profile_photo_ids FROM users WHERE id=$1 FOR UPDATE", c.UserID).Scan(&previous, &extra); err != nil {
		_ = s.blobs.Delete(ctx, key)
		writeError(w, 500, "internal", "storage")
		return
	}
	if gallery && previous != nil {
		if len(extra) >= profilePhotoLimit-1 {
			_ = s.blobs.Delete(ctx, key)
			writeError(w, 409, "profile_photos_full", "maximum 20 profile photos")
			return
		}
		extra = append([]string{*previous}, extra...)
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
		UPDATE users SET avatar_media_id = $1, profile_photo_ids=$3, updated_at = now() WHERE id = $2`, id, c.UserID, extra); err != nil {
		_ = s.blobs.Delete(ctx, key)
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	// Legacy replace requests retire the old avatar only. A feed attachment
	// selected via PATCH remains a feed attachment, even when detached.
	var retired string
	if !gallery && previous != nil {
		if err := tx.QueryRow(ctx, `WITH retired AS (UPDATE feed_media SET status='deleted'
            WHERE owner_id=$1 AND id=$2 AND storage_key='avatars/'||id RETURNING storage_key)
            SELECT coalesce((SELECT storage_key FROM retired),'')`, c.UserID, *previous).Scan(&retired); err != nil {
			_ = s.blobs.Delete(ctx, key)
			writeError(w, 500, "internal", "storage")
			return
		}
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	if retired != "" {
		_ = s.blobs.Delete(ctx, retired)
	}
	s.GetMe(w, r, c)
}

func (s *Server) ProfilePhotos(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var ids []string
	err := s.pool.QueryRow(r.Context(), `SELECT array_remove(array_prepend(avatar_media_id,profile_photo_ids),NULL)
        FROM users WHERE id=$1 AND deleted_at IS NULL AND status='active'`, r.PathValue("id")).Scan(&ids)
	if err != nil {
		writeError(w, 404, "not_found", "profile not found")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, 200, ids)
}

func (s *Server) DeleteAvatar(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.changePhoto(w, r, c, "", true)
}

func (s *Server) RemoveProfilePhoto(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.changePhoto(w, r, c, r.PathValue("photo"), true)
}

func (s *Server) MakePrimaryPhoto(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.changePhoto(w, r, c, r.PathValue("photo"), false)
}

func (s *Server) changePhoto(w http.ResponseWriter, r *http.Request, c session.Claims, photo string, remove bool) {
	ctx := r.Context()
	fail := func() { writeError(w, 500, "internal", "storage") }
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		fail()
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var ids []string
	if err := tx.QueryRow(ctx, `SELECT array_remove(array_prepend(avatar_media_id,profile_photo_ids),NULL)
        FROM users WHERE id=$1 FOR UPDATE`, c.UserID).Scan(&ids); err != nil {
		fail()
		return
	}
	if photo == "" && remove {
		if len(ids) == 0 {
			_ = tx.Rollback(ctx)
			s.GetMe(w, r, c)
			return
		}
		photo = ids[0]
	}
	index := slices.Index(ids, photo)
	if index < 0 {
		writeError(w, 404, "not_found", "profile photo not found")
		return
	}
	ids = slices.Delete(ids, index, index+1)
	if !remove {
		ids = append([]string{photo}, ids...)
	}
	var primary *string
	if len(ids) > 0 {
		primary = &ids[0]
		ids = ids[1:]
	}
	if _, err := tx.Exec(ctx, `UPDATE users SET avatar_media_id=$2,profile_photo_ids=$3,updated_at=now() WHERE id=$1`, c.UserID, primary, ids); err != nil {
		fail()
		return
	}
	var retired string
	if remove {
		if err := tx.QueryRow(ctx, `WITH retired AS (UPDATE feed_media SET status='deleted'
            WHERE owner_id=$1 AND id=$2 AND storage_key='avatars/'||id RETURNING storage_key)
            SELECT coalesce((SELECT storage_key FROM retired),'')`, c.UserID, photo).Scan(&retired); err != nil {
			fail()
			return
		}
	}
	if err := tx.Commit(ctx); err != nil {
		fail()
		return
	}
	if retired != "" {
		_ = s.blobs.Delete(ctx, retired)
	}
	s.GetMe(w, r, c)
}
