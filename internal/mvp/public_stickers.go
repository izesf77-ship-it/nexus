package mvp

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/session"
)

func publicStickerCache(w http.ResponseWriter, r *http.Request, tag, policy string) bool {
	w.Header().Set("Cache-Control", policy)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	etag := strconv.Quote(tag)
	w.Header().Set("ETag", etag)
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return true
	}
	return false
}
func (s *Server) StickerCatalog(w http.ResponseWriter, r *http.Request) {
	var doc json.RawMessage
	var version int
	err := s.pool.QueryRow(r.Context(), "SELECT version,manifest FROM nexus_sticker_catalog ORDER BY version DESC LIMIT 1").Scan(&version, &doc)
	if isNoRows(err) {
		doc = json.RawMessage(`{"version":0,"packs":[]}`)
	} else if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	if !publicStickerCache(w, r, "nx-stickers-"+strconv.Itoa(version), "public, max-age=60, must-revalidate") {
		writeJSON(w, 200, doc)
	}
}
func (s *Server) StickerAsset(w http.ResponseWriter, r *http.Request) {
	key := r.PathValue("digest")
	if len(key) != 64 {
		writeError(w, 404, "not_found", "asset")
		return
	}
	var b []byte
	err := s.pool.QueryRow(r.Context(), "SELECT content FROM nexus_sticker_assets WHERE digest=$1", key).Scan(&b)
	if isNoRows(err) {
		writeError(w, 404, "not_found", "asset")
		return
	}
	h := sha256.Sum256(b)
	if err != nil || hex.EncodeToString(h[:]) != key {
		writeError(w, 500, "internal", "storage")
		return
	}
	if !publicStickerCache(w, r, key, "public, max-age=31536000, immutable") {
		writeJSON(w, 200, map[string][]byte{"data": b})
	}
}

type stickerLibrary struct {
	Revision int64  `json:"revision"`
	Blob     []byte `json:"blob"`
}

func (s *Server) StickerLibrary(w http.ResponseWriter, r *http.Request, c session.Claims) {
	w.Header().Set("Cache-Control", "private, no-store")
	var doc stickerLibrary
	var err error
	if r.Method == http.MethodPut {
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 180000))
		dec.DisallowUnknownFields()
		if dec.Decode(&doc) != nil || dec.Decode(new(any)) != io.EOF || doc.Revision < 0 || len(doc.Blob) < 30 || len(doc.Blob) > 131072 {
			writeError(w, 400, "invalid_library", "sealed document required")
			return
		}
		if d, e := s.abuse.Consume(r.Context(), abuse.User(c.UserID), abuse.Rule{Name: "stickers:library:hour", Window: time.Hour, Limit: 1200}); e != nil {
			writeError(w, 500, "internal", "storage")
			return
		} else if !d.Allowed {
			writeLimit(w, d, "too many library updates")
			return
		}
		// A stale device cannot overwrite a newer collection, including first insert.
		if doc.Revision == 0 {
			err = s.pool.QueryRow(r.Context(), "INSERT INTO nexus_sticker_library(user_id,revision,sealed) VALUES ($1,1,$2) ON CONFLICT DO NOTHING RETURNING revision", c.UserID, doc.Blob).Scan(&doc.Revision)
		} else {
			err = s.pool.QueryRow(r.Context(), "UPDATE nexus_sticker_library SET sealed=$2,revision=revision+1 WHERE user_id=$1 AND revision=$3 RETURNING revision", c.UserID, doc.Blob, doc.Revision).Scan(&doc.Revision)
		}
		if isNoRows(err) {
			writeError(w, 409, "library_conflict", "reload collection")
			return
		}
	} else {
		err = s.pool.QueryRow(r.Context(), "SELECT revision,sealed FROM nexus_sticker_library WHERE user_id=$1", c.UserID).Scan(&doc.Revision, &doc.Blob)
		if isNoRows(err) {
			err = nil
			doc.Blob = []byte{}
		}
	}
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	writeJSON(w, 200, doc)
}
