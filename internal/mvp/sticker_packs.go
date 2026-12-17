package mvp

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/session"
)

// Sticker pack sync ("UserSavedPacks").
//
// The client encrypts a pack into one opaque bundle with a random 32-byte pack
// key and keeps the key in the MLS envelope that carries the sticker. The
// server stores only ciphertext plus the hash of the capability token:
//
//	PUT    /v1/sticker-packs/{id}/bundle   publish or update (owner only)
//	GET    /v1/sticker-packs/{id}/bundle   fetch ciphertext (owner, saved user,
//	                                       or a valid pack token)
//	GET    /v1/sticker-packs/saved         the caller's collection, including
//	                                       both owned and saved packs
//	POST   /v1/sticker-packs/{id}/save     add to the caller's collection
//	DELETE /v1/sticker-packs/{id}/save     remove from the caller's collection;
//	                                       for the owner this deletes the pack
//	DELETE /v1/sticker-packs/{id}          owner-only delete
//
// Title, author and sticker composition live inside the encrypted bundle (and
// in the MLS message), so none of it is visible here. pack_key_wrap is the pack
// key sealed with a key derived from the account seed: it lets the same account
// decrypt the pack on another device, while the server stays unable to do so.

const (
	maxStickerBundleBytes = 8 << 20
	maxStickerKeyWrapLen  = 256
	minStickerKeyWrapLen  = 32
	maxStickerRevision    = 1_000_000
)

var stickerPackIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{7,63}$`)

// StickerPackView is one entry of the caller's collection.
type StickerPackView struct {
	PackID    string `json:"pack_id"`
	OwnerID   string `json:"owner_id"`
	Role      string `json:"role"`
	Revision  int    `json:"revision"`
	SavedAt   string `json:"saved_at"`
	Available bool   `json:"available"`
	KeyWrap   string `json:"key_wrap"`
}

type stickerPackSavedList struct {
	Packs []StickerPackView `json:"packs"`
}

func validStickerPackID(id string) bool {
	if !stickerPackIDPattern.MatchString(id) {
		return false
	}
	// Built-in packs are generated on every device and "custom-mine" is the
	// legacy local-only collection; neither may be claimed on the server.
	if strings.HasPrefix(id, "builtin-") || id == "custom-mine" {
		return false
	}
	return true
}

func decodeStickerBase64(value string) ([]byte, bool) {
	if value == "" {
		return nil, false
	}
	if raw, err := base64.StdEncoding.DecodeString(value); err == nil {
		return raw, true
	}
	if raw, err := base64.RawStdEncoding.DecodeString(value); err == nil {
		return raw, true
	}
	if raw, err := base64.RawURLEncoding.DecodeString(value); err == nil {
		return raw, true
	}
	return nil, false
}

// stickerPackTokenHash hashes the capability token exactly as the client does:
// SHA-256 over the UTF-8 token string. Only the hash is stored.
func stickerPackTokenHash(token string) []byte {
	sum := sha256.Sum256([]byte(token))
	return sum[:]
}

func stickerPackTokenHeader(r *http.Request) string {
	return strings.TrimSpace(r.Header.Get("X-Nexus-Pack-Token"))
}

// stickerPackAccess reports whether the caller may read the ciphertext of a
// pack. The owner always may; a saved row is enough for every other device of
// the same account; without a row, a valid capability token is required. The
// token is never accepted from a URL, so it does not end up in access logs.
func (s *Server) stickerPackAccess(ctx context.Context, packID, userID string, ownerID string, packStatus string, tokenHash []byte, token string) bool {
	if packStatus != "active" {
		return false
	}
	if ownerID == userID {
		return true
	}
	var exists bool
	if err := s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM user_saved_packs WHERE user_id = $1 AND pack_id = $2)`,
		userID, packID).Scan(&exists); err == nil && exists {
		return true
	}
	if token != "" && constantTimeEqual(stickerPackTokenHash(token), tokenHash) {
		return true
	}
	return false
}

type stickerPackRow struct {
	OwnerID      string
	Revision     int
	TokenHash    []byte
	StorageKey   string
	BundleSize   int64
	BundleSHA256 []byte
	Status       string
}

func (s *Server) loadStickerPack(ctx context.Context, packID string) (stickerPackRow, error) {
	var row stickerPackRow
	err := s.pool.QueryRow(ctx, `
		SELECT owner_id, revision, share_token_hash, storage_key, bundle_size,
		       coalesce(bundle_sha256, ''::bytea), status
		FROM sticker_packs WHERE id = $1`, packID).
		Scan(&row.OwnerID, &row.Revision, &row.TokenHash, &row.StorageKey,
			&row.BundleSize, &row.BundleSHA256, &row.Status)
	return row, err
}

// StickerPackBundleUpload publishes or updates a pack. The entire update is one
// raw request so metadata, ciphertext and revision cannot disagree: bundle
// bytes and the sealed owner key travel with the request that bumps revision.
//
// Headers:
//
//	X-Nexus-Pack-Token-Hash:      base64 SHA-256 of the capability token
//	X-Nexus-Pack-Key-Wrap:        base64 pack key sealed for the owner
//	X-Nexus-Pack-Expected-Revision: 0/absent on create, current revision on update
func (s *Server) StickerPackUploadBundle(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if s.blobs == nil {
		writeError(w, http.StatusServiceUnavailable, "storage_unavailable", "blob storage is not configured")
		return
	}
	packID := r.PathValue("id")
	if !validStickerPackID(packID) {
		writeError(w, http.StatusBadRequest, "invalid_pack_id", "invalid sticker pack id")
		return
	}
	if dec, err := s.abuse.Consume(r.Context(), abuse.User(c.UserID),
		abuse.Rule{Name: "stickers:pack:publish:hour", Window: time.Hour, Limit: 60}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many sticker pack updates, slow down")
		return
	}

	tokenHash, ok := decodeStickerBase64(strings.TrimSpace(r.Header.Get("X-Nexus-Pack-Token-Hash")))
	if !ok || len(tokenHash) != 32 {
		writeError(w, http.StatusBadRequest, "invalid_token_hash", "X-Nexus-Pack-Token-Hash must be 32 bytes base64")
		return
	}
	keyWrap, ok := decodeStickerBase64(strings.TrimSpace(r.Header.Get("X-Nexus-Pack-Key-Wrap")))
	if !ok || len(keyWrap) < minStickerKeyWrapLen || len(keyWrap) > maxStickerKeyWrapLen {
		writeError(w, http.StatusBadRequest, "invalid_key_wrap", "X-Nexus-Pack-Key-Wrap is missing or has an unsupported size")
		return
	}
	var expectedRevision int
	if raw := strings.TrimSpace(r.Header.Get("X-Nexus-Pack-Expected-Revision")); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 0 || parsed > maxStickerRevision {
			writeError(w, http.StatusBadRequest, "invalid_revision", "X-Nexus-Pack-Expected-Revision is invalid")
			return
		}
		expectedRevision = parsed
	}

	body := http.MaxBytesReader(w, r.Body, maxStickerBundleBytes+1)
	bundle, err := io.ReadAll(body)
	if err != nil {
		writeError(w, http.StatusRequestEntityTooLarge, "too_large",
			fmt.Sprintf("bundle must be 1..%d bytes", maxStickerBundleBytes))
		return
	}
	if len(bundle) == 0 || len(bundle) > maxStickerBundleBytes {
		writeError(w, http.StatusBadRequest, "invalid_bundle",
			fmt.Sprintf("bundle must be 1..%d bytes", maxStickerBundleBytes))
		return
	}
	digest := sha256.Sum256(bundle)

	storageKey := fmt.Sprintf("sticker-packs/%s/%s", packID, newULID())
	if err := s.blobs.Put(r.Context(), storageKey, bytes.NewReader(bundle), int64(len(bundle))); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not store sticker pack")
		return
	}
	dropNew := func() { _ = s.blobs.Delete(context.Background(), storageKey) }

	tx, err := s.pool.Begin(r.Context())
	if err != nil {
		dropNew()
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(r.Context()) }()

	var ownerID, oldKey, status string
	var currentRevision int
	err = tx.QueryRow(r.Context(), `
		SELECT owner_id, revision, storage_key, status FROM sticker_packs
		WHERE id = $1 FOR UPDATE`, packID).Scan(&ownerID, &currentRevision, &oldKey, &status)
	creating := isNoRows(err)
	if err != nil && !creating {
		dropNew()
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	newRevision := 1
	if !creating {
		if ownerID != c.UserID {
			dropNew()
			writeError(w, http.StatusForbidden, "forbidden", "only the pack owner can update it")
			return
		}
		if status != "active" {
			dropNew()
			writeError(w, http.StatusConflict, "pack_deleted", "sticker pack was deleted")
			return
		}
		if expectedRevision == 0 || expectedRevision != currentRevision {
			dropNew()
			w.Header().Set("X-Nexus-Pack-Current-Revision", strconv.Itoa(currentRevision))
			writeError(w, http.StatusConflict, "revision_conflict",
				"pack revision changed; fetch the pack and retry")
			return
		}
		if currentRevision >= maxStickerRevision {
			dropNew()
			writeError(w, http.StatusConflict, "revision_limit", "sticker pack revision limit reached")
			return
		}
		newRevision = currentRevision + 1
	} else if expectedRevision != 0 {
		dropNew()
		writeError(w, http.StatusConflict, "revision_conflict", "pack does not exist yet")
		return
	}

	if creating {
		_, err = tx.Exec(r.Context(), `
			INSERT INTO sticker_packs
				(id, owner_id, revision, share_token_hash, storage_key, bundle_size, bundle_sha256, status)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'active')`,
			packID, c.UserID, newRevision, tokenHash, storageKey, len(bundle), digest[:])
	} else {
		_, err = tx.Exec(r.Context(), `
			UPDATE sticker_packs
			SET revision = $2, share_token_hash = $3, storage_key = $4,
			    bundle_size = $5, bundle_sha256 = $6, updated_at = now()
			WHERE id = $1 AND owner_id = $7`,
			packID, newRevision, tokenHash, storageKey, len(bundle), digest[:], c.UserID)
	}
	if err != nil {
		dropNew()
		writeError(w, http.StatusInternalServerError, "internal", "could not save sticker pack")
		return
	}
	// The owner's own collection row is what lets a fresh sign-in on another
	// device obtain the sealed key. It is written in the same transaction as
	// the pack, so a pack never exists without a way for its owner to sync it.
	if _, err := tx.Exec(r.Context(), `
		INSERT INTO user_saved_packs (user_id, pack_id, role, pack_key_wrap, revision)
		VALUES ($1, $2, 'owner', $3, $4)
		ON CONFLICT (user_id, pack_id) DO UPDATE
		SET role = 'owner', pack_key_wrap = EXCLUDED.pack_key_wrap,
		    revision = EXCLUDED.revision, updated_at = now()`,
		c.UserID, packID, keyWrap, newRevision); err != nil {
		dropNew()
		writeError(w, http.StatusInternalServerError, "internal", "could not save sticker pack key")
		return
	}
	if err := tx.Commit(r.Context()); err != nil {
		dropNew()
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}
	if !creating && oldKey != "" && oldKey != storageKey {
		_ = s.blobs.Delete(context.Background(), oldKey)
	}

	statusCode := http.StatusCreated
	if !creating {
		statusCode = http.StatusOK
	}
	writeJSON(w, statusCode, map[string]any{
		"pack_id":       packID,
		"revision":      newRevision,
		"bundle_size":   len(bundle),
		"bundle_sha256": base64.StdEncoding.EncodeToString(digest[:]),
	})
}

// StickerPackBundle serves the ciphertext. Authentication is always required;
// beyond that the caller must own the pack, have it in their saved collection,
// or present the capability token from the MLS message.
func (s *Server) StickerPackBundle(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if s.blobs == nil {
		writeError(w, http.StatusServiceUnavailable, "storage_unavailable", "blob storage is not configured")
		return
	}
	packID := r.PathValue("id")
	if !validStickerPackID(packID) {
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	row, err := s.loadStickerPack(r.Context(), packID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	// A pack that is gone and a pack the caller may not read look the same
	// from here: the id alone must not reveal that somebody else's pack exists.
	if !s.stickerPackAccess(r.Context(), packID, c.UserID, row.OwnerID, row.Status,
		row.TokenHash, stickerPackTokenHeader(r)) {
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	if row.StorageKey == "" || row.BundleSize <= 0 {
		writeError(w, http.StatusGone, "pack_unavailable", "sticker pack content is unavailable")
		return
	}
	rc, err := s.blobs.Get(r.Context(), row.StorageKey)
	if err != nil {
		writeError(w, http.StatusGone, "pack_unavailable", "sticker pack content is unavailable")
		return
	}
	defer rc.Close()

	etag := `"` + base64.StdEncoding.EncodeToString(row.BundleSHA256) + `"`
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", fmt.Sprint(row.BundleSize))
	w.Header().Set("X-Nexus-Pack-Revision", strconv.Itoa(row.Revision))
	w.Header().Set("X-Nexus-Pack-Owner", row.OwnerID)
	w.Header().Set("X-Content-SHA256", base64.StdEncoding.EncodeToString(row.BundleSHA256))
	w.Header().Set("ETag", etag)
	// The bytes are encrypted, but access is per-user (or token), so no shared
	// cache and no persistent browser cache may keep them.
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if match := r.Header.Get("If-None-Match"); match != "" && match == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.WriteHeader(http.StatusOK)
	_, _ = io.Copy(w, rc)
}

// StickerPackListSaved returns the caller's collection: packs they own and
// packs they saved. key_wrap is per user and per pack; a client unwraps it with
// the key derived from the account seed to obtain the pack key on a new device.
func (s *Server) StickerPackListSaved(w http.ResponseWriter, r *http.Request, c session.Claims) {
	rows, err := s.pool.Query(r.Context(), `
		SELECT sp.id, sp.owner_id, usp.role, sp.revision, usp.saved_at,
		       (sp.status = 'active' AND sp.storage_key <> ''), usp.pack_key_wrap
		FROM user_saved_packs usp
		JOIN sticker_packs sp ON sp.id = usp.pack_id
		WHERE usp.user_id = $1
		ORDER BY usp.saved_at DESC, sp.id`, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not list sticker packs")
		return
	}
	defer rows.Close()
	out := stickerPackSavedList{Packs: make([]StickerPackView, 0)}
	for rows.Next() {
		var item StickerPackView
		var savedAt time.Time
		var keyWrap []byte
		if err := rows.Scan(&item.PackID, &item.OwnerID, &item.Role, &item.Revision,
			&savedAt, &item.Available, &keyWrap); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "could not read sticker packs")
			return
		}
		item.SavedAt = savedAt.UTC().Format(time.RFC3339)
		item.KeyWrap = base64.StdEncoding.EncodeToString(keyWrap)
		out.Packs = append(out.Packs, item)
	}
	if err := rows.Err(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not read sticker packs")
		return
	}
	writeJSON(w, http.StatusOK, out)
}

// StickerPackSave adds a received pack to the caller's collection. The
// capability token from the MLS message is the proof that the caller received
// the share; the sealed pack key is stored for the caller's other devices.
// Saving twice is idempotent and never creates a duplicate row.
func (s *Server) StickerPackSave(w http.ResponseWriter, r *http.Request, c session.Claims) {
	packID := r.PathValue("id")
	if !validStickerPackID(packID) {
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	if dec, err := s.abuse.Consume(r.Context(), abuse.User(c.UserID),
		abuse.Rule{Name: "stickers:pack:save:hour", Window: time.Hour, Limit: 300}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many sticker pack saves, slow down")
		return
	}
	var req struct {
		Token   string `json:"token"`
		KeyWrap string `json:"key_wrap"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	token := strings.TrimSpace(req.Token)
	if len(token) < 16 || len(token) > 256 {
		writeError(w, http.StatusBadRequest, "invalid_token", "token is required")
		return
	}
	keyWrap, ok := decodeStickerBase64(req.KeyWrap)
	if !ok || len(keyWrap) < minStickerKeyWrapLen || len(keyWrap) > maxStickerKeyWrapLen {
		writeError(w, http.StatusBadRequest, "invalid_key_wrap", "key_wrap is missing or has an unsupported size")
		return
	}

	tx, err := s.pool.Begin(r.Context())
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(r.Context()) }()

	var ownerID, status string
	var revision int
	var tokenHash []byte
	err = tx.QueryRow(r.Context(), `
		SELECT owner_id, status, revision, share_token_hash FROM sticker_packs
		WHERE id = $1`, packID).Scan(&ownerID, &status, &revision, &tokenHash)
	if isNoRows(err) || (err == nil && status != "active") {
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !constantTimeEqual(stickerPackTokenHash(token), tokenHash) {
		// Wrong capability token: the same answer as a missing pack.
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	role := "saved"
	if ownerID == c.UserID {
		role = "owner"
	}
	if _, err := tx.Exec(r.Context(), `
		INSERT INTO user_saved_packs (user_id, pack_id, role, pack_key_wrap, revision)
		VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (user_id, pack_id) DO UPDATE
		SET pack_key_wrap = EXCLUDED.pack_key_wrap,
		    revision = EXCLUDED.revision,
		    role = EXCLUDED.role,
		    updated_at = now()`,
		c.UserID, packID, role, keyWrap, revision); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not save sticker pack")
		return
	}
	if err := tx.Commit(r.Context()); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"pack_id": packID, "owner_id": ownerID, "role": role, "revision": revision,
	})
}

// StickerPackRemove removes a pack from the caller's collection. For the owner
// "remove from my collection" means the shared copy is deleted: recipients keep
// their local copy, their saved rows remain and the pack shows as unavailable.
func (s *Server) StickerPackRemove(w http.ResponseWriter, r *http.Request, c session.Claims) {
	packID := r.PathValue("id")
	if !validStickerPackID(packID) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "removed"})
		return
	}
	var ownerID, status, storageKey string
	err := s.pool.QueryRow(r.Context(), `
		SELECT owner_id, status, storage_key FROM sticker_packs WHERE id = $1`,
		packID).Scan(&ownerID, &status, &storageKey)
	if isNoRows(err) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "removed"})
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if ownerID == c.UserID {
		s.deleteStickerPack(w, r, c, packID)
		return
	}
	if _, err := s.pool.Exec(r.Context(), `
		DELETE FROM user_saved_packs WHERE user_id = $1 AND pack_id = $2`,
		c.UserID, packID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not remove sticker pack")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "removed"})
}

// StickerPackDelete deletes the shared pack (owner only). The ciphertext blob
// is removed; other users' saved rows survive so their clients can report the
// pack as unavailable instead of silently dropping it.
func (s *Server) StickerPackDelete(w http.ResponseWriter, r *http.Request, c session.Claims) {
	packID := r.PathValue("id")
	if !validStickerPackID(packID) {
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	var ownerID string
	err := s.pool.QueryRow(r.Context(), `SELECT owner_id FROM sticker_packs WHERE id = $1`, packID).Scan(&ownerID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "sticker pack not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if ownerID != c.UserID {
		writeError(w, http.StatusForbidden, "forbidden", "only the pack owner can delete it")
		return
	}
	s.deleteStickerPack(w, r, c, packID)
}

func (s *Server) deleteStickerPack(w http.ResponseWriter, r *http.Request, c session.Claims, packID string) {
	tx, err := s.pool.Begin(r.Context())
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(r.Context()) }()
	var ownerID, storageKey, status string
	var revision int
	err = tx.QueryRow(r.Context(), `
		SELECT owner_id, storage_key, status, revision FROM sticker_packs
		WHERE id = $1 FOR UPDATE`, packID).Scan(&ownerID, &storageKey, &status, &revision)
	if isNoRows(err) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "deleted"})
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if ownerID != c.UserID {
		writeError(w, http.StatusForbidden, "forbidden", "only the pack owner can delete it")
		return
	}
	if status == "active" {
		if _, err := tx.Exec(r.Context(), `
			UPDATE sticker_packs
			SET status = 'deleted', storage_key = '', bundle_size = 0,
			    bundle_sha256 = NULL, revision = $2, updated_at = now()
			WHERE id = $1`, packID, revision+1); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "could not delete sticker pack")
			return
		}
	}
	// The owner no longer sees it in their collection. Other users' rows stay
	// so that their clients can tell "removed on the server" from "never saved".
	if _, err := tx.Exec(r.Context(), `
		DELETE FROM user_saved_packs WHERE user_id = $1 AND pack_id = $2`,
		c.UserID, packID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not delete sticker pack")
		return
	}
	if err := tx.Commit(r.Context()); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}
	if storageKey != "" && s.blobs != nil {
		_ = s.blobs.Delete(context.Background(), storageKey)
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "deleted"})
}
