package mvp

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"

	"github.com/nexusgram/nexus/internal/session"
)

// BlobStore abstracts local development storage and S3-compatible storage.
// Only ciphertext is ever written here.
type BlobStore interface {
	Put(ctx context.Context, key string, r io.Reader, size int64) error
	Get(ctx context.Context, key string) (io.ReadCloser, error)
	Delete(ctx context.Context, key string) error
}

// LocalBlobStore stores blobs as files under a root directory (development).
type LocalBlobStore struct{ root string }

func NewLocalBlobStore(root string) (*LocalBlobStore, error) {
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, err
	}
	return &LocalBlobStore{root: root}, nil
}

func (l *LocalBlobStore) path(key string) string {
	clean := filepath.Clean("/" + key)
	return filepath.Join(l.root, clean)
}

func (l *LocalBlobStore) Put(_ context.Context, key string, r io.Reader, _ int64) error {
	p := l.path(key)
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	tmp := p + ".tmp"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	if _, err := io.Copy(f, r); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

func (l *LocalBlobStore) Get(_ context.Context, key string) (io.ReadCloser, error) {
	return os.Open(l.path(key))
}

func (l *LocalBlobStore) Delete(_ context.Context, key string) error {
	return os.Remove(l.path(key))
}

type uploadInitRequest struct {
	ChatID      string `json:"chat_id"`
	Size        int64  `json:"size"`
	ChunkSize   int    `json:"chunk_size"`
	TotalChunks int    `json:"total_chunks"`
	SHA256      string `json:"sha256"`
	MIME        string `json:"mime"`
	Kind        string `json:"kind"`
}

const maxAttachmentBytes = 2 * 1024 * 1024 * 1024

var allowedKinds = map[string]bool{"image": true, "video": true, "audio": true, "voice": true, "document": true}

func (s *Server) InitUpload(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if s.blobs == nil {
		writeError(w, http.StatusServiceUnavailable, "storage_unavailable", "blob storage is not configured")
		return
	}
	var req uploadInitRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Size <= 0 || req.Size > maxAttachmentBytes {
		writeError(w, http.StatusBadRequest, "invalid_size", "size must be 1..2GiB")
		return
	}
	if req.ChunkSize < 64*1024 || req.ChunkSize > 8*1024*1024 {
		writeError(w, http.StatusBadRequest, "invalid_chunk_size", "chunk_size must be 64KiB..8MiB")
		return
	}
	wantChunks := int((req.Size + int64(req.ChunkSize) - 1) / int64(req.ChunkSize))
	if req.TotalChunks != wantChunks {
		writeError(w, http.StatusBadRequest, "invalid_chunks", "total_chunks does not match size")
		return
	}
	if !allowedKinds[req.Kind] {
		writeError(w, http.StatusBadRequest, "invalid_kind", "unsupported attachment kind")
		return
	}
	digest, err := base64.StdEncoding.DecodeString(req.SHA256)
	if err != nil || len(digest) != 32 {
		digest, err = base64.RawURLEncoding.DecodeString(req.SHA256)
		if err != nil || len(digest) != 32 {
			writeError(w, http.StatusBadRequest, "invalid_hash", "sha256 must be 32 bytes base64")
			return
		}
	}
	if _, err := s.membership(r, req.ChatID, c.UserID); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	}
	id := newULID()
	_, err = s.pool.Exec(r.Context(), `
		INSERT INTO uploads (id, owner_id, device_id, chat_id, size, chunk_size, total_chunks, sha256, mime, kind)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`,
		id, c.UserID, c.DeviceID, req.ChatID, req.Size, req.ChunkSize, req.TotalChunks, digest, req.MIME, req.Kind)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not create upload")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"upload_id": id, "chunk_size": req.ChunkSize, "total_chunks": req.TotalChunks})
}

func (s *Server) UploadChunk(w http.ResponseWriter, r *http.Request, c session.Claims) {
	uploadID := r.PathValue("id")
	index, err := parsePositive(r.PathValue("index"))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "chunk index")
		return
	}
	var owner, chatID string
	var chunkSize, total int
	var status string
	err = s.pool.QueryRow(r.Context(), `
		SELECT owner_id, coalesce(chat_id, ''), chunk_size, total_chunks, status
		FROM uploads WHERE id = $1`, uploadID).Scan(&owner, &chatID, &chunkSize, &total, &status)
	if isNoRows(err) || owner != c.UserID {
		writeError(w, http.StatusNotFound, "not_found", "upload not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if status != "open" {
		writeError(w, http.StatusConflict, "closed", "upload is not open")
		return
	}
	if index <= 0 || index > int64(total) {
		writeError(w, http.StatusBadRequest, "invalid_request", "chunk index out of range")
		return
	}
	body := http.MaxBytesReader(w, r.Body, int64(chunkSize))
	if err := s.blobs.Put(r.Context(), fmt.Sprintf("uploads/%s/%d", uploadID, index), body, int64(chunkSize)); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "chunk store: "+err.Error())
		return
	}
	_, err = s.pool.Exec(r.Context(), `
		UPDATE uploads SET received_chunks = (
			SELECT array_agg(DISTINCT x) FROM unnest(received_chunks || $1::int[]) AS x
		) WHERE id = $2`, []int32{int32(index)}, uploadID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "chunk record: "+err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"status": "ok", "index": index})
}

func (s *Server) CompleteUpload(w http.ResponseWriter, r *http.Request, c session.Claims) {
	uploadID := r.PathValue("id")
	var owner, chatID, status string
	var size int64
	var total int
	var digest []byte
	var mime, kind string
	err := s.pool.QueryRow(r.Context(), `
		SELECT owner_id, coalesce(chat_id, ''), size, total_chunks, sha256, mime, kind, status
		FROM uploads WHERE id = $1`, uploadID).
		Scan(&owner, &chatID, &size, &total, &digest, &mime, &kind, &status)
	if isNoRows(err) || owner != c.UserID {
		writeError(w, http.StatusNotFound, "not_found", "upload not found")
		return
	}
	if status == "complete" {
		writeJSON(w, http.StatusOK, map[string]any{"status": "complete", "upload_id": uploadID})
		return
	}
	var received int
	if err := s.pool.QueryRow(r.Context(),
		`SELECT cardinality(received_chunks) FROM uploads WHERE id = $1`, uploadID).Scan(&received); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if received != total {
		writeError(w, http.StatusConflict, "incomplete", fmt.Sprintf("%d of %d chunks received", received, total))
		return
	}

	attachmentID := newULID()
	key := fmt.Sprintf("attachments/%s", attachmentID)
	pr, pw := io.Pipe()
	go func() {
		var werr error
		for i := 1; i <= total; i++ {
			rc, err := s.blobs.Get(context.Background(), fmt.Sprintf("uploads/%s/%d", uploadID, i))
			if err != nil {
				werr = err
				break
			}
			_, err = io.Copy(pw, rc)
			_ = rc.Close()
			if err != nil {
				werr = err
				break
			}
		}
		_ = pw.CloseWithError(werr)
	}()
	if err := s.blobs.Put(r.Context(), key, pr, size); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not assemble attachment")
		return
	}
	// Verify plaintext-agnostic integrity of the ciphertext.
	f, err := s.blobs.Get(r.Context(), key)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	h := sha256.New()
	n, _ := io.Copy(h, f)
	_ = f.Close()
	if n != size || !constantTimeEqual(h.Sum(nil), digest) {
		_ = s.blobs.Delete(r.Context(), key)
		writeError(w, http.StatusBadRequest, "hash_mismatch", "assembled ciphertext does not match sha256/size")
		return
	}

	tx, err := s.pool.Begin(r.Context())
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(r.Context()) }()
	if _, err := tx.Exec(r.Context(), `
		INSERT INTO attachments (id, upload_id, owner_id, size, sha256, mime, kind, storage_key)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
		attachmentID, uploadID, c.UserID, size, digest, mime, kind, key); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(r.Context(), `
		UPDATE uploads SET status = 'complete', completed_at = now() WHERE id = $1`, uploadID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(r.Context()); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"attachment_id": attachmentID, "size": size, "sha256": base64.StdEncoding.EncodeToString(digest),
		"mime": mime, "kind": kind,
	})
}

func (s *Server) DownloadAttachment(w http.ResponseWriter, r *http.Request, c session.Claims) {
	id := r.PathValue("id")
	var key, chatID string
	var size int64
	var digest []byte
	err := s.pool.QueryRow(r.Context(), `
		SELECT a.storage_key, coalesce(u.chat_id, ''), a.size, a.sha256
		FROM attachments a JOIN uploads u ON u.id = a.upload_id
		WHERE a.id = $1`, id).Scan(&key, &chatID, &size, &digest)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "attachment not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if chatID != "" {
		if _, err := s.membership(r, chatID, c.UserID); err != nil {
			writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
			return
		}
	}
	rc, err := s.blobs.Get(r.Context(), key)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "blob missing")
		return
	}
	defer rc.Close()
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", fmt.Sprint(size))
	w.Header().Set("X-Content-SHA256", base64.StdEncoding.EncodeToString(digest))
	w.WriteHeader(http.StatusOK)
	_, _ = io.Copy(w, rc)
}

func (s *Server) AbortUpload(w http.ResponseWriter, r *http.Request, c session.Claims) {
	uploadID := r.PathValue("id")
	tag, err := s.pool.Exec(r.Context(), `
		UPDATE uploads SET status = 'aborted' WHERE id = $1 AND owner_id = $2 AND status = 'open'`,
		uploadID, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 0 {
		writeError(w, http.StatusNotFound, "not_found", "upload not found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "aborted"})
}
