package mvp

import (
	"bytes"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/session"
)

const (
	feedImageLimit = 8 << 20
	feedVideoLimit = 64 << 20
	feedMaxPixels  = 50_000_000
)

// FeedUploadMedia accepts public post attachments. Unlike chat attachments,
// these are stored as-is: a public post cannot be end-to-end encrypted and
// pretending otherwise would be worse than saying so. The type is sniffed from
// bytes, never trusted from the client, and SVG is rejected because it is a
// script container wearing an image's extension.
func (s *Server) FeedUploadMedia(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if dec, err := s.abuse.Consume(r.Context(), abuse.User(c.UserID),
		abuse.Rule{Name: "feed:media:hour", Window: time.Hour, Limit: 30}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many uploads, slow down")
		return
	}
	if err := r.ParseMultipartForm(1 << 20); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "multipart/form-data is required")
		return
	}
	file, header, err := r.FormFile("file")
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "file field is required")
		return
	}
	defer file.Close()

	head := make([]byte, 512)
	n, err := io.ReadFull(file, head)
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		writeError(w, http.StatusBadRequest, "invalid_request", "cannot read file")
		return
	}
	head = head[:n]
	kind, mime := sniffFeedMedia(head)
	if kind == "" {
		writeError(w, http.StatusUnsupportedMediaType, "unsupported_media",
			"only JPEG, PNG and MP4 are accepted")
		return
	}

	limit := int64(feedImageLimit)
	if kind == "video" {
		limit = feedVideoLimit
	}
	if header.Size > limit {
		writeError(w, http.StatusRequestEntityTooLarge, "too_large",
			fmt.Sprintf("limit is %d bytes for %s", limit, kind))
		return
	}

	var (
		width, height int
		size          int64
		payload       io.Reader
		videoCounter  *countingReader
	)
	if kind == "image" {
		data, err := io.ReadAll(io.LimitReader(io.MultiReader(bytes.NewReader(head), file), limit+1))
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "cannot read file")
			return
		}
		if int64(len(data)) > limit {
			writeError(w, http.StatusRequestEntityTooLarge, "too_large", "image is larger than 8 MiB")
			return
		}
		cfg, _, err := image.DecodeConfig(bytes.NewReader(data))
		if err != nil {
			writeError(w, http.StatusUnsupportedMediaType, "unsupported_media", "image header is not readable")
			return
		}
		if cfg.Width <= 0 || cfg.Height <= 0 || cfg.Width*cfg.Height > feedMaxPixels {
			writeError(w, http.StatusBadRequest, "image_too_large", "image dimensions are not supported")
			return
		}
		width, height = cfg.Width, cfg.Height
		size = int64(len(data))
		payload = bytes.NewReader(data)
	} else {
		// Video is streamed: the first 512 bytes were already consumed for the
		// sniff, so they are prepended and the rest is counted as it flows.
		videoCounter = &countingReader{r: io.MultiReader(bytes.NewReader(head), file)}
		payload = io.LimitReader(videoCounter, limit+1)
	}

	id := newULID()
	key := "feed/" + id

	if err := s.blobs.Put(r.Context(), key, payload, size); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if kind == "video" {
		size = videoCounter.n
		if size > limit {
			_ = s.blobs.Delete(r.Context(), key)
			writeError(w, http.StatusRequestEntityTooLarge, "too_large", "video is larger than 64 MiB")
			return
		}
	}

	if _, err := s.pool.Exec(r.Context(), `
		INSERT INTO feed_media (id, owner_id, kind, mime, bytes, width, height, storage_key)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
		id, c.UserID, kind, mime, size, nullInt(width), nullInt(height), key); err != nil {
		_ = s.blobs.Delete(r.Context(), key)
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	response := map[string]any{
		"id": id, "kind": kind, "mime": mime, "bytes": size,
		"url": "/v1/feed/media/" + id,
	}
	if width > 0 {
		response["width"] = width
		response["height"] = height
	}
	writeJSON(w, http.StatusCreated, response)
}

// FeedMedia serves public attachments. The id is unguessable and the content
// is public by design; there is no per-viewer authorization to check.
func (s *Server) FeedMedia(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var mime, key, status string
	var size int64
	err := s.pool.QueryRow(r.Context(), `
		SELECT mime, storage_key, status, bytes FROM feed_media WHERE id = $1`, id).
		Scan(&mime, &key, &status, &size)
	if err != nil || status != "ready" {
		http.NotFound(w, r)
		return
	}
	reader, err := s.blobs.Get(r.Context(), key)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer reader.Close()

	w.Header().Set("Content-Type", mime)
	w.Header().Set("Content-Length", fmt.Sprintf("%d", size))
	w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Disposition", "inline")
	w.WriteHeader(http.StatusOK)
	_, _ = io.Copy(w, reader)
}

func sniffFeedMedia(head []byte) (kind, mime string) {
	switch {
	case len(head) >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF:
		return "image", "image/jpeg"
	case len(head) >= 8 && bytes.Equal(head[:8], []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}):
		return "image", "image/png"
	case len(head) >= 12 && bytes.Equal(head[4:8], []byte("ftyp")):
		brand := string(head[8:12])
		switch brand {
		case "isom", "iso2", "mp41", "mp42", "avc1", "M4V ", "qt  ":
			return "video", "video/mp4"
		}
	}
	return "", ""
}

func nullInt(value int) *int {
	if value == 0 {
		return nil
	}
	return &value
}

// FeedBookmarks returns the viewer's saved posts.
func (s *Server) FeedBookmarks(w http.ResponseWriter, r *http.Request, c session.Claims) {
	limit := clampFeedLimit(atoiDefault(r.URL.Query().Get("limit"), feedPageDefault))
	posts, err := s.feedPosts(r.Context(), c.UserID,
		`EXISTS (SELECT 1 FROM post_bookmarks b WHERE b.post_id = p.id AND b.user_id = $1) AND `+feedChannelVisible,
		nil, "p.created_at DESC", limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "bookmarks")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"posts": posts})
}

// FeedPinPost pins one post on the author's own profile (or on a channel the
// caller administers). The unique partial index guarantees there is never a
// second pinned row to fight over.
func (s *Server) FeedPinPost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedPin(w, r, c, true)
}

func (s *Server) FeedUnpinPost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedPin(w, r, c, false)
}

func (s *Server) feedPin(w http.ResponseWriter, r *http.Request, c session.Claims, pin bool) {
	ctx := r.Context()
	postID := r.PathValue("id")
	var authorID, kind string
	var channelID *string
	err := s.pool.QueryRow(ctx, `
		SELECT author_id, kind, channel_id FROM posts WHERE id = $1 AND deleted_at IS NULL`, postID).
		Scan(&authorID, &kind, &channelID)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "post not found")
		return
	}
	if kind == "reply" || kind == "repost" {
		writeError(w, http.StatusBadRequest, "invalid_pin", "only original posts and quotes can be pinned")
		return
	}
	if !s.canEditPost(ctx, c.UserID, authorID, channelID) {
		writeError(w, http.StatusForbidden, "forbidden", "only the author can pin this post")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if pin {
		if channelID == nil {
			_, _ = tx.Exec(ctx, `UPDATE posts SET pinned = false
				WHERE author_id = $1 AND channel_id IS NULL AND pinned`, authorID)
		} else {
			_, _ = tx.Exec(ctx, `UPDATE posts SET pinned = false
				WHERE channel_id = $1 AND pinned`, *channelID)
		}
	}
	if _, err := tx.Exec(ctx, `UPDATE posts SET pinned = $2 WHERE id = $1`, postID, pin); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"pinned": pin})
}

// FeedHashtag returns posts carrying one tag.
func (s *Server) FeedHashtag(w http.ResponseWriter, r *http.Request, c session.Claims) {
	tag := strings.ToLower(strings.TrimPrefix(r.PathValue("tag"), "#"))
	if !feedTopicRe.MatchString(tag) {
		writeError(w, http.StatusBadRequest, "invalid_tag", "tag is not valid")
		return
	}
	limit := clampFeedLimit(atoiDefault(r.URL.Query().Get("limit"), feedPageDefault))
	posts, err := s.feedPosts(r.Context(), c.UserID,
		`EXISTS (SELECT 1 FROM post_hashtags ph WHERE ph.post_id = p.id AND ph.tag = $2) AND `+feedChannelVisible,
		[]any{tag}, "p.created_at DESC", limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "hashtag")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"tag": tag, "posts": posts})
}
