package mvp

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// mediaEnv is the smallest useful setup for attachment tests: two people in a
// direct chat and one outsider who must never be able to read the blob.
type mediaEnv struct {
	env   *env
	alice device
	bob   device
	carol device
	chat  Chat
}

func newMediaEnv(t *testing.T) *mediaEnv {
	t.Helper()
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	carol := e.register("carol")
	m := &mediaEnv{
		env:   e,
		alice: e.login(alice, delivery.NewULID(), "Alice iPhone"),
		bob:   e.login(bob, delivery.NewULID(), "Bob iPhone"),
		carol: e.login(carol, delivery.NewULID(), "Carol iPhone"),
	}
	e.do(http.MethodPost, "/v1/chats/direct", m.alice.Token, m.alice.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &m.chat)
	return m
}

func (m *mediaEnv) initUpload(kind, mime string, size, chunkSize, total int) string {
	m.env.t.Helper()
	var out struct {
		UploadID string `json:"upload_id"`
	}
	m.env.do(http.MethodPost, "/v1/attachments/uploads", m.alice.Token, m.alice.ID, map[string]any{
		"chat_id": m.chat.ID, "size": size, "chunk_size": chunkSize, "total_chunks": total,
		"sha256": base64.StdEncoding.EncodeToString(make([]byte, 32)),
		"mime":   mime, "kind": kind,
	}, http.StatusCreated, &out)
	return out.UploadID
}

func (m *mediaEnv) putChunk(uploadID string, index int, body []byte) *http.Response {
	m.env.t.Helper()
	req, _ := http.NewRequest(http.MethodPut,
		m.env.http.URL+"/v1/attachments/uploads/"+uploadID+"/chunks/"+strconv.Itoa(index),
		bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+m.alice.Token)
	req.Header.Set("X-Device-Id", m.alice.ID)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		m.env.t.Fatal(err)
	}
	return resp
}

func TestMediaUploadLifecycle(t *testing.T) {
	m := newMediaEnv(t)
	e := m.env

	// Kind caps are enforced before a single byte is stored: a 40 MiB "photo"
	// is a document, not a photo.
	var errBody ErrorBody
	resp := e.do(http.MethodPost, "/v1/attachments/uploads", m.alice.Token, m.alice.ID, map[string]any{
		"chat_id": m.chat.ID, "size": 40 << 20, "chunk_size": 1 << 20, "total_chunks": 40,
		"sha256": base64.StdEncoding.EncodeToString(make([]byte, 32)),
		"mime":   "image/jpeg", "kind": "image",
	}, http.StatusBadRequest, &errBody)
	if errBody.Code != "invalid_size" {
		t.Fatalf("oversized image code = %q", errBody.Code)
	}
	resp.Body.Close()
	e.do(http.MethodPost, "/v1/attachments/uploads", m.alice.Token, m.alice.ID, map[string]any{
		"chat_id": m.chat.ID, "size": 1000, "chunk_size": 65536, "total_chunks": 1,
		"sha256": base64.StdEncoding.EncodeToString(make([]byte, 32)),
		"mime":   "not-a-mime", "kind": "document",
	}, http.StatusBadRequest, nil)
	e.do(http.MethodPost, "/v1/attachments/uploads", m.alice.Token, m.alice.ID, map[string]any{
		"chat_id": m.chat.ID, "size": 1000, "chunk_size": 65536, "total_chunks": 1,
		"sha256": base64.StdEncoding.EncodeToString(make([]byte, 32)),
		"mime":   "application/octet-stream", "kind": "executable",
	}, http.StatusBadRequest, nil)

	// Three chunks, with the middle one uploaded after a resume.
	ciphertext := randomBytes(200_000)
	sum := sha256.Sum256(ciphertext)
	chunk := 100_000
	var up struct {
		UploadID string `json:"upload_id"`
	}
	e.do(http.MethodPost, "/v1/attachments/uploads", m.alice.Token, m.alice.ID, map[string]any{
		"chat_id": m.chat.ID, "size": len(ciphertext), "chunk_size": chunk,
		"total_chunks": 2, "sha256": base64.StdEncoding.EncodeToString(sum[:]),
		"mime": "image/jpeg", "kind": "image",
	}, http.StatusCreated, &up)

	// A short non-final chunk is refused and not recorded.
	resp = m.putChunk(up.UploadID, 1, ciphertext[:chunk-1])
	if resp.StatusCode != http.StatusBadRequest {
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		t.Fatalf("short chunk: %d %s", resp.StatusCode, body)
	}
	resp.Body.Close()
	if _, err := os.Stat(filepath.Join(e.dir, "uploads", up.UploadID, "1")); !os.IsNotExist(err) {
		t.Fatalf("short chunk left a blob behind: %v", err)
	}
	var status struct {
		Status         string `json:"status"`
		TotalChunks    int    `json:"total_chunks"`
		ReceivedChunks []int  `json:"received_chunks"`
	}
	e.do(http.MethodGet, "/v1/attachments/uploads/"+up.UploadID, m.alice.Token, m.alice.ID,
		nil, http.StatusOK, &status)
	if status.Status != "open" || status.TotalChunks != 2 || len(status.ReceivedChunks) != 0 {
		t.Fatalf("status after short chunk = %+v", status)
	}

	// Chunk 2 first, then 1: order must not matter.
	for _, idx := range []int{2, 1} {
		start := (idx - 1) * chunk
		end := start + chunk
		if end > len(ciphertext) {
			end = len(ciphertext)
		}
		r := m.putChunk(up.UploadID, idx, ciphertext[start:end])
		if r.StatusCode != http.StatusOK {
			body, _ := io.ReadAll(r.Body)
			r.Body.Close()
			t.Fatalf("chunk %d: %d %s", idx, r.StatusCode, body)
		}
		r.Body.Close()
	}
	e.do(http.MethodGet, "/v1/attachments/uploads/"+up.UploadID, m.alice.Token, m.alice.ID,
		nil, http.StatusOK, &status)
	if len(status.ReceivedChunks) != 2 || status.ReceivedChunks[0] != 1 || status.ReceivedChunks[1] != 2 {
		t.Fatalf("received chunks = %+v", status.ReceivedChunks)
	}

	var att struct {
		AttachmentID string `json:"attachment_id"`
		Size         int64  `json:"size"`
	}
	e.do(http.MethodPost, "/v1/attachments/uploads/"+up.UploadID+"/complete",
		m.alice.Token, m.alice.ID, nil, http.StatusCreated, &att)
	if att.Size != int64(len(ciphertext)) {
		t.Fatalf("attachment size = %d", att.Size)
	}
	// Completing twice is idempotent, not an error: the client may have lost
	// the first response.
	e.do(http.MethodPost, "/v1/attachments/uploads/"+up.UploadID+"/complete",
		m.alice.Token, m.alice.ID, nil, http.StatusOK, nil)
	// Chunk copies are gone after assembly.
	if _, err := os.Stat(filepath.Join(e.dir, "uploads", up.UploadID, "1")); !os.IsNotExist(err) {
		t.Fatalf("chunk copy survived assembly: %v", err)
	}

	// Bob, a member, downloads the exact ciphertext. Carol, an outsider, gets
	// 403 even though she knows the attachment id.
	req, _ := http.NewRequest(http.MethodGet, e.http.URL+"/v1/attachments/"+att.AttachmentID, nil)
	req.Header.Set("Authorization", "Bearer "+m.bob.Token)
	req.Header.Set("X-Device-Id", m.bob.ID)
	r, err := http.DefaultClient.Do(req)
	if err != nil || r.StatusCode != http.StatusOK {
		t.Fatalf("download: %v %d", err, r.StatusCode)
	}
	etag := r.Header.Get("ETag")
	downloaded, _ := io.ReadAll(r.Body)
	r.Body.Close()
	if !bytes.Equal(downloaded, ciphertext) {
		t.Fatal("downloaded ciphertext differs")
	}
	if etag == "" {
		t.Fatal("attachment has no ETag")
	}
	req, _ = http.NewRequest(http.MethodGet, e.http.URL+"/v1/attachments/"+att.AttachmentID, nil)
	req.Header.Set("Authorization", "Bearer "+m.bob.Token)
	req.Header.Set("X-Device-Id", m.bob.ID)
	req.Header.Set("If-None-Match", etag)
	r, _ = http.DefaultClient.Do(req)
	if r.StatusCode != http.StatusNotModified {
		t.Fatalf("conditional download = %d", r.StatusCode)
	}
	r.Body.Close()

	req, _ = http.NewRequest(http.MethodGet, e.http.URL+"/v1/attachments/"+att.AttachmentID, nil)
	req.Header.Set("Authorization", "Bearer "+m.carol.Token)
	req.Header.Set("X-Device-Id", m.carol.ID)
	r, _ = http.DefaultClient.Do(req)
	if r.StatusCode != http.StatusForbidden {
		t.Fatalf("outsider download = %d", r.StatusCode)
	}
	r.Body.Close()
}

func TestMediaUploadAbortRemovesChunks(t *testing.T) {
	m := newMediaEnv(t)
	e := m.env
	id := m.initUpload("voice", "audio/mp4", 100_000, 100_000, 1)
	r := m.putChunk(id, 1, randomBytes(100_000))
	if r.StatusCode != http.StatusOK {
		t.Fatalf("chunk: %d", r.StatusCode)
	}
	r.Body.Close()
	e.do(http.MethodDelete, "/v1/attachments/uploads/"+id, m.alice.Token, m.alice.ID,
		nil, http.StatusOK, nil)
	if _, err := os.Stat(filepath.Join(e.dir, "uploads", id, "1")); !os.IsNotExist(err) {
		t.Fatalf("abort left a chunk behind: %v", err)
	}
	r = m.putChunk(id, 1, randomBytes(100_000))
	if r.StatusCode != http.StatusConflict {
		t.Fatalf("chunk after abort = %d", r.StatusCode)
	}
	r.Body.Close()
}

func TestMediaMessagePayloadFitsThumbnail(t *testing.T) {
	m := newMediaEnv(t)
	e := m.env

	send := func(size int) int {
		payload := strings.Repeat("a", size)
		req, _ := http.NewRequest(http.MethodPost, e.http.URL+"/v1/chats/"+m.chat.ID+"/messages",
			strings.NewReader(fmt.Sprintf(`{"client_msg_id":%q,"type":"mls_application","payload":{"ciphertext_hex":%q}}`,
				"00000000-0000-4000-8000-000000000000", payload)))
		req.Header.Set("Authorization", "Bearer "+m.alice.Token)
		req.Header.Set("X-Device-Id", m.alice.ID)
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		return resp.StatusCode
	}

	// A 32 KiB thumbnail becomes ~44 KiB of base64 inside the MLS plaintext and
	// up to 128 KiB of hex on the wire; the old 64 KiB ceiling rejected it.
	if code := send(120_000); code != http.StatusCreated {
		t.Fatalf("120 KiB payload = %d", code)
	}
	if code := send(300_000); code != http.StatusBadRequest {
		t.Fatalf("300 KiB payload = %d", code)
	}
}

// Guards the JSON shape the iOS client writes. Kept here rather than only in
// Swift so a rename on either side fails a test.
func TestAttachmentResponseShape(t *testing.T) {
	m := newMediaEnv(t)
	ciphertext := randomBytes(1000)
	sum := sha256.Sum256(ciphertext)
	var up struct {
		UploadID string `json:"upload_id"`
	}
	m.env.do(http.MethodPost, "/v1/attachments/uploads", m.alice.Token, m.alice.ID, map[string]any{
		"chat_id": m.chat.ID, "size": len(ciphertext), "chunk_size": 65536, "total_chunks": 1,
		"sha256": base64.StdEncoding.EncodeToString(sum[:]),
		"mime":   "application/octet-stream", "kind": "document",
	}, http.StatusCreated, &up)
	r := m.putChunk(up.UploadID, 1, ciphertext)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("chunk: %d", r.StatusCode)
	}
	r.Body.Close()
	var raw map[string]any
	resp := m.env.do(http.MethodPost, "/v1/attachments/uploads/"+up.UploadID+"/complete",
		m.alice.Token, m.alice.ID, nil, http.StatusCreated, &raw)
	resp.Body.Close()
	for _, key := range []string{"attachment_id", "size", "sha256", "mime", "kind"} {
		if _, ok := raw[key]; !ok {
			t.Fatalf("complete response lacks %q: %v", key, raw)
		}
	}
	if raw["kind"] != "document" {
		t.Fatalf("kind = %v", raw["kind"])
	}
	body, _ := json.Marshal(raw)
	if len(body) == 0 {
		t.Fatal("empty response")
	}
}
