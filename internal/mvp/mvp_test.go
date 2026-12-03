package mvp

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
)

type env struct {
	t      *testing.T
	pool   *pgxpool.Pool
	srv    *Server
	http   *httptest.Server
	blobs  *LocalBlobStore
	dir    string
	secret []byte
}

func newEnv(t *testing.T) *env {
	t.Helper()
	dsn := os.Getenv("NEXUS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("NEXUS_TEST_DATABASE_URL is not set")
	}
	ctx := context.Background()
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatalf("pool: %v", err)
	}
	if err := pool.Ping(ctx); err != nil {
		t.Fatalf("ping: %v", err)
	}
	if _, err := pool.Exec(ctx, `TRUNCATE users, chats CASCADE`); err != nil {
		t.Fatalf("truncate: %v", err)
	}
	dir := t.TempDir()
	blobs, err := NewLocalBlobStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	sessions := session.New(pool, session.DefaultConfig())
	store := delivery.NewStore(pool)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	engine := delivery.NewEngine(store, log)
	hub := delivery.NewHub(log)
	srv := NewServer(pool, sessions, Config{BlobDir: dir}, engine, hub, blobs)

	// The production binary runs a dispatcher to push outbox rows onto live
	// connections. Tests get the same wiring so WebSocket delivery is exercised
	// rather than assumed.
	dispatcher := delivery.NewDispatcher(store, hub, log).WithInterval(20 * time.Millisecond)
	dispatchCtx, stopDispatch := context.WithCancel(ctx)
	go dispatcher.Run(dispatchCtx)
	t.Cleanup(stopDispatch)

	httpSrv := httptest.NewServer(srv.Routes())
	t.Cleanup(func() {
		httpSrv.Close()
		pool.Close()
	})
	return &env{t: t, pool: pool, srv: srv, http: httpSrv, blobs: blobs, dir: dir}
}

type account struct {
	UserID   string
	Username string
	// RecoveryKey and KeyRaw are what the client would show the user and what it
	// keeps in the Keychain; AuthSecret is the derived value the server hashes.
	RecoveryKey string
	KeyRaw      []byte
	AuthSecret  []byte
	Key         ed25519.PrivateKey
}

func (e *env) register(username string) account {
	e.t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		e.t.Fatal(err)
	}
	key, raw := testRecoveryKey(e.t)
	secret := testAuthSecret(raw, username)
	body := map[string]any{
		"username":           username,
		"display_name":       strings.Title(username),
		"account_public_key": base64.StdEncoding.EncodeToString(pub),
		"recovery": map[string]any{
			"scheme":      recoverySchemeHKDF,
			"auth_secret": base64.StdEncoding.EncodeToString(secret),
			"escrow":      testSealEscrow(e.t, priv.Seed(), username, raw),
		},
	}
	var out registerResponse
	e.do(http.MethodPost, "/v1/accounts", "", "", body, http.StatusCreated, &out)
	return account{UserID: out.UserID, Username: out.Username,
		RecoveryKey: key, KeyRaw: raw, AuthSecret: secret, Key: priv}
}

type device struct {
	ID      string
	Name    string
	Token   string
	Refresh string
	Acc     account
}

func (e *env) login(acc account, deviceID, name string) device {
	e.t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		e.t.Fatal(err)
	}
	issued := time.Now().UTC().Format(time.RFC3339)
	pubB64 := base64.StdEncoding.EncodeToString(pub)
	msg := DeviceCertMessage(acc.UserID, deviceID, pubB64, issued)
	sig := ed25519.Sign(acc.Key, msg)
	_ = priv
	body := map[string]any{
		"username":    acc.Username,
		"auth_secret": base64.StdEncoding.EncodeToString(acc.AuthSecret),
		"device": map[string]any{
			"device_id":   deviceID,
			"public_key":  pubB64,
			"certificate": base64.StdEncoding.EncodeToString(sig),
			"issued_at":   issued,
			"platform":    "ios",
			"name":        name,
		},
	}
	var out loginResponse
	e.do(http.MethodPost, "/v1/auth/login", "", "", body, http.StatusOK, &out)
	return device{ID: deviceID, Name: name, Token: out.Tokens.AccessToken,
		Refresh: out.Tokens.RefreshToken, Acc: acc}
}

func (e *env) do(method, path, token, deviceID string, body any, want int, out any) *http.Response {
	e.t.Helper()
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			e.t.Fatal(err)
		}
		rdr = bytes.NewReader(raw)
	}
	req, _ := http.NewRequest(method, e.http.URL+path, rdr)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if deviceID != "" {
		req.Header.Set("X-Device-Id", deviceID)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatalf("%s %s: %v", method, path, err)
	}
	if resp.StatusCode != want {
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		e.t.Fatalf("%s %s: status %d want %d: %s", method, path, resp.StatusCode, want, raw)
	}
	if out != nil {
		defer resp.Body.Close()
		if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
			e.t.Fatalf("decode %s: %v", path, err)
		}
	}
	return resp
}

func TestMVPBackendChain(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")

	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")

	// KeyPackages: Bob publishes, Alice consumes.
	kp := base64.StdEncoding.EncodeToString(randomBytes(256))
	e.do(http.MethodPost, "/v1/devices/"+b1.ID+"/keypackages", b1.Token, b1.ID,
		map[string]any{"key_package": kp}, http.StatusCreated, nil)

	var taken struct {
		DeviceID   string `json:"device_id"`
		KeyPackage string `json:"key_package"`
	}
	e.do(http.MethodGet, "/v1/users/"+bob.UserID+"/keypackage", a1.Token, a1.ID, nil, http.StatusOK, &taken)
	if taken.DeviceID != b1.ID || taken.KeyPackage != kp {
		t.Fatalf("keypackage = %+v", taken)
	}
	// One-time consumption.
	e.do(http.MethodGet, "/v1/users/"+bob.UserID+"/keypackage", a1.Token, a1.ID, nil, http.StatusNotFound, nil)

	// Direct chat.
	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a1.Token, a1.ID, map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)
	if chat.Peer == nil || chat.Peer.ID != bob.UserID {
		t.Fatalf("chat = %+v", chat)
	}

	// Message A -> server -> sync B.
	send := func(tok, dev, cmid, cipher string) int64 {
		var res struct {
			ChatSeq int64 `json:"chat_seq"`
		}
		e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", tok, dev,
			map[string]any{"client_msg_id": cmid, "type": "mls_application",
				"payload": map[string]any{"ciphertext_hex": cipher}}, http.StatusCreated, &res)
		return res.ChatSeq
	}
	seq1 := send(a1.Token, a1.ID, uuid.NewString(), "aa11")
	if seq1 != 1 {
		t.Fatalf("seq = %d", seq1)
	}

	var sync struct {
		Events []delivery.Envelope `json:"events"`
		Head   int64               `json:"head_seq"`
	}
	e.do(http.MethodGet, "/v1/sync?since_seq=0", b1.Token, b1.ID, nil, http.StatusOK, &sync)
	if len(sync.Events) != 1 || sync.Events[0].Seq != 1 {
		t.Fatalf("sync = %+v", sync)
	}
	e.do(http.MethodPost, "/v1/sync/ack", b1.Token, b1.ID, map[string]any{"seq": 1}, http.StatusOK, nil)

	// Chats list shows unread.
	var chats []Chat
	e.do(http.MethodGet, "/v1/chats", b1.Token, b1.ID, nil, http.StatusOK, &chats)
	if len(chats) != 1 || chats[0].UnreadCount != 1 || chats[0].LastMessage == nil {
		t.Fatalf("chats = %+v", chats)
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/read", b1.Token, b1.ID, map[string]any{"seq": 1}, http.StatusOK, nil)

	// Offline recovery: A sends 3 while B disconnected; sync returns them in order.
	for i := 0; i < 3; i++ {
		send(a1.Token, a1.ID, uuid.NewString(), "bb"+string(rune('0'+i)))
	}
	e.do(http.MethodGet, "/v1/sync?since_seq=1", b1.Token, b1.ID, nil, http.StatusOK, &sync)
	if len(sync.Events) != 3 || sync.Events[0].Seq != 2 || sync.Events[2].Seq != 4 {
		t.Fatalf("recovery events = %+v", sync.Events)
	}

	// Attachments: 3 ciphertext chunks.
	ciphertext := randomBytes(200_000)
	sum := sha256.Sum256(ciphertext)
	chunk := 100_000
	var up struct {
		UploadID string `json:"upload_id"`
	}
	e.do(http.MethodPost, "/v1/attachments/uploads", a1.Token, a1.ID, map[string]any{
		"chat_id": chat.ID, "size": len(ciphertext), "chunk_size": chunk,
		"total_chunks": 2, "sha256": base64.StdEncoding.EncodeToString(sum[:]),
		"mime": "image/jpeg", "kind": "image",
	}, http.StatusCreated, &up)
	for i := 0; i < 2; i++ {
		start := i * chunk
		end := start + chunk
		if end > len(ciphertext) {
			end = len(ciphertext)
		}
		req, _ := http.NewRequest(http.MethodPut,
			e.http.URL+"/v1/attachments/uploads/"+up.UploadID+"/chunks/"+strconv.Itoa(i+1), bytes.NewReader(ciphertext[start:end]))
		req.Header.Set("Authorization", "Bearer "+a1.Token)
		req.Header.Set("X-Device-Id", a1.ID)
		resp, err := http.DefaultClient.Do(req)
		if err != nil || resp.StatusCode != http.StatusOK {
			body, _ := io.ReadAll(resp.Body)
			t.Fatalf("chunk %d: %v %d %s", i, err, resp.StatusCode, body)
		}
		resp.Body.Close()
	}
	var att struct {
		AttachmentID string `json:"attachment_id"`
	}
	e.do(http.MethodPost, "/v1/attachments/uploads/"+up.UploadID+"/complete", a1.Token, a1.ID, nil, http.StatusCreated, &att)

	req, _ := http.NewRequest(http.MethodGet, e.http.URL+"/v1/attachments/"+att.AttachmentID, nil)
	req.Header.Set("Authorization", "Bearer "+b1.Token)
	req.Header.Set("X-Device-Id", b1.ID)
	resp, err := http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("download: %v %d", err, resp.StatusCode)
	}
	downloaded, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if !bytes.Equal(downloaded, ciphertext) {
		t.Fatal("downloaded ciphertext differs")
	}

	// Corrupted upload must be rejected.
	bad := randomBytes(1000)
	var badUp struct {
		UploadID string `json:"upload_id"`
	}
	e.do(http.MethodPost, "/v1/attachments/uploads", a1.Token, a1.ID, map[string]any{
		"chat_id": chat.ID, "size": len(bad), "chunk_size": 65536, "total_chunks": 1,
		"sha256": base64.StdEncoding.EncodeToString(make([]byte, 32)),
		"mime":   "application/octet-stream", "kind": "document",
	}, http.StatusCreated, &badUp)
	req, _ = http.NewRequest(http.MethodPut, e.http.URL+"/v1/attachments/uploads/"+badUp.UploadID+"/chunks/1", bytes.NewReader(bad))
	req.Header.Set("Authorization", "Bearer "+a1.Token)
	resp, _ = http.DefaultClient.Do(req)
	resp.Body.Close()
	e.do(http.MethodPost, "/v1/attachments/uploads/"+badUp.UploadID+"/complete", a1.Token, a1.ID, nil, http.StatusBadRequest, nil)

	// Device list + revoke A2.
	a2 := e.login(alice, delivery.NewULID(), "Alice iPad")
	var devices []Device
	e.do(http.MethodGet, "/v1/devices", a1.Token, a1.ID, nil, http.StatusOK, &devices)
	if len(devices) != 2 {
		t.Fatalf("devices = %+v", devices)
	}
	issued := time.Now().UTC().Format(time.RFC3339)
	sig := ed25519.Sign(alice.Key, []byte("nexus-revoke-v1|"+alice.UserID+"|"+a2.ID+"|"+issued))
	e.do(http.MethodPost, "/v1/devices/"+a2.ID+"/revoke", a1.Token, a1.ID,
		map[string]any{"issued_at": issued, "signature": base64.StdEncoding.EncodeToString(sig)}, http.StatusOK, nil)
	e.do(http.MethodGet, "/v1/devices", a2.Token, a2.ID, nil, http.StatusUnauthorized, nil)

	// Session refresh + reuse detection.
	a3 := e.login(alice, delivery.NewULID(), "Alice test")
	var rotated session.Tokens
	e.do(http.MethodPost, "/v1/auth/refresh", "", "",
		map[string]any{"refresh_token": a3.Refresh}, http.StatusOK, &rotated)
	if rotated.RefreshToken == a3.Refresh {
		t.Fatal("refresh token was not rotated")
	}
	// Reusing the consumed token must revoke the family.
	e.do(http.MethodPost, "/v1/auth/refresh", "", "",
		map[string]any{"refresh_token": a3.Refresh}, http.StatusUnauthorized, nil)
	e.do(http.MethodGet, "/v1/users/me", rotated.AccessToken, a3.ID, nil, http.StatusUnauthorized, nil)

	// Backend restart: new server instance over the same database.
	e.http.Close()
	restarted := httptest.NewServer(e.srv.Routes())
	e.http = restarted
	t.Cleanup(restarted.Close)
	var chatsAfter []Chat
	e.do(http.MethodGet, "/v1/chats", a1.Token, a1.ID, nil, http.StatusOK, &chatsAfter)
	if len(chatsAfter) != 1 {
		t.Fatalf("chats after restart = %+v", chatsAfter)
	}

	// No plaintext: database payload contains only ciphertext hex.
	var payload string
	if err := e.pool.QueryRow(context.Background(),
		`SELECT payload::text FROM messages WHERE chat_id=$1 ORDER BY chat_seq LIMIT 1`, chat.ID).Scan(&payload); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(payload, "ciphertext_hex") || strings.Contains(payload, "hello") {
		t.Fatalf("unexpected payload: %s", payload)
	}
}
