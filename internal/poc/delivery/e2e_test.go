package delivery

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

// TestE2E_Go_Postgres_WS_MLS is the Stage 3 end-to-end test:
// Go HTTP/WS + PostgreSQL + persistent Rust MLS core (separate process per
// operation). It requires NEXUS_CRYPTO_CLI pointing at nexus-crypto-cli.
func TestE2E_Go_Postgres_WS_MLS(t *testing.T) {
	cli := os.Getenv("NEXUS_CRYPTO_CLI")
	if cli == "" {
		t.Skip("NEXUS_CRYPTO_CLI is not set; build with: cargo build -p nexus-crypto --bin nexus-crypto-cli")
	}

	h := newHarness(t)
	ctx := context.Background()
	dir := t.TempDir()

	// --- identity / devices -------------------------------------------------
	alice, err := h.store.CreateUser(ctx, "Alice")
	if err != nil {
		t.Fatalf("user: %v", err)
	}
	bob, err := h.store.CreateUser(ctx, "Bob")
	if err != nil {
		t.Fatalf("user: %v", err)
	}
	a1, err := NewDevice(ctx, h.store, h.secret, alice, "ios", "A1")
	if err != nil {
		t.Fatalf("device: %v", err)
	}
	b1, err := NewDevice(ctx, h.store, h.secret, bob, "android", "B1")
	if err != nil {
		t.Fatalf("device: %v", err)
	}
	chatID, err := h.store.CreateDirectChat(ctx, alice, bob)
	if err != nil {
		t.Fatalf("chat: %v", err)
	}
	gidHex := hex.EncodeToString([]byte(chatID))
	keyA := strings.Repeat("11", 32)
	keyB := strings.Repeat("22", 32)
	stateA := dir + "/a1.state"
	stateB := dir + "/b1.state"

	// --- MLS group creation (each step is a separate process) ---------------
	runCLI(t, cli, "create", "device-a1", stateA, keyA)
	runCLI(t, cli, "create", "device-b1", stateB, keyB)
	kpB := dir + "/b1.kp"
	runCLI(t, cli, "keypackage", "device-b1", stateB, keyB, kpB)
	runCLI(t, cli, "create-group", "device-a1", stateA, keyA, gidHex)
	add := addMember(t, cli, "device-a1", stateA, keyA, gidHex, kpB)
	welcomeB := dir + "/b1.welcome"
	writeHex(t, welcomeB, add.WelcomeHex)
	runCLI(t, cli, "join", "device-b1", stateB, keyB, gidHex, welcomeB)

	// --- message 1: A1 -> server -> WS -> B1 -> MLS -------------------------
	wsB := h.dial(b1.Token, b1.DeviceID, 0)
	marker1 := "e2e-secret-1"
	ct1 := encryptCLI(t, cli, "device-a1", stateA, keyA, gidHex, marker1, dir+"/pt1")
	res1 := postMLS(t, h, a1, chatID, "mls_application", map[string]any{
		"ciphertext_hex": ct1,
	}, "e2e-msg-1")
	_ = deliverAndProcess(t, h, wsB, b1.DeviceID, cli, "device-b1", stateB, keyB, gidHex, res1, marker1, dir+"/ct")

	// --- server restart, state continues ------------------------------------
	restartServer(t, h)
	wsB2 := h.dial(b1.Token, b1.DeviceID, h.ackedSeq(b1.DeviceID))
	marker2 := "e2e-secret-2"
	ct2 := encryptCLI(t, cli, "device-a1", stateA, keyA, gidHex, marker2, dir+"/pt2")
	res2 := postMLS(t, h, a1, chatID, "mls_application", map[string]any{
		"ciphertext_hex": ct2,
	}, "e2e-msg-2")
	_ = deliverAndProcess(t, h, wsB2, b1.DeviceID, cli, "device-b1", stateB, keyB, gidHex, res2, marker2, dir+"/ct")

	// --- add A2 (second device of Alice) ------------------------------------
	a2, err := NewDevice(ctx, h.store, h.secret, alice, "ios", "A2")
	if err != nil {
		t.Fatalf("device: %v", err)
	}
	keyA2 := strings.Repeat("33", 32)
	stateA2 := dir + "/a2.state"
	runCLI(t, cli, "create", "device-a2", stateA2, keyA2)
	kpA2 := dir + "/a2.kp"
	runCLI(t, cli, "keypackage", "device-a2", stateA2, keyA2, kpA2)

	add2 := addMember(t, cli, "device-a1", stateA, keyA, gidHex, kpA2)
	wsB3 := h.dial(b1.Token, b1.DeviceID, h.ackedSeq(b1.DeviceID))
	commitRes := postMLS(t, h, a1, chatID, "mls_commit", map[string]any{
		"commit_hex": add2.CommitHex,
	}, "e2e-commit-a2")
	_ = deliverCommit(t, h, wsB3, b1.DeviceID, cli, "device-b1", stateB, keyB, gidHex, commitRes, dir+"/commit")
	welcomeA2 := dir + "/a2.welcome"
	writeHex(t, welcomeA2, add2.WelcomeHex)
	runCLI(t, cli, "join", "device-a2", stateA2, keyA2, gidHex, welcomeA2)

	wsA2 := h.dial(a2.Token, a2.DeviceID, 0)
	marker3 := "e2e-secret-3"
	ct3 := encryptCLI(t, cli, "device-a1", stateA, keyA, gidHex, marker3, dir+"/pt3")
	res3 := postMLS(t, h, a1, chatID, "mls_application", map[string]any{
		"ciphertext_hex": ct3,
	}, "e2e-msg-3")
	d := NewDispatcher(h.store, h.hub, h.testLogger())
	h.drain(d, b1.DeviceID)
	h.drain(d, a2.DeviceID)
	evB, ok := wsB3.next(3 * time.Second)
	if !ok {
		t.Fatal("B1 did not receive message for A2 epoch")
	}
	assertProcessed(t, cli, "device-b1", stateB, keyB, gidHex, evB, marker3, dir+"/ct")
	ackAndWait(t, h, wsB3, b1.DeviceID, evB.Seq)
	evA2, ok := wsA2.next(3 * time.Second)
	if !ok {
		t.Fatal("A2 did not receive message")
	}
	// A2 may first receive the commit that added it (the server fans out to all
	// member devices). A stale commit is ignored; the application follows.
	for {
		out, err := processCLI(t, cli, "device-a2", stateA2, keyA2, gidHex, evA2, dir+"/ct")
		if err != nil || strings.Contains(out, `"commit"`) || strings.Contains(out, `"proposal"`) {
			ackAndWait(t, h, wsA2, a2.DeviceID, evA2.Seq)
			evA2, ok = wsA2.next(3 * time.Second)
			if !ok {
				t.Fatal("A2 did not receive the application message")
			}
			continue
		}
		var res struct {
			Kind         string `json:"kind"`
			PlaintextHex string `json:"plaintext_hex"`
		}
		if err := json.Unmarshal([]byte(out), &res); err != nil {
			t.Fatalf("a2 process json: %v (%s)", err, out)
		}
		if string(mustHex(t, res.PlaintextHex)) != marker3 {
			t.Fatalf("A2 plaintext = %q, want %q", mustHex(t, res.PlaintextHex), marker3)
		}
		ackAndWait(t, h, wsA2, a2.DeviceID, evA2.Seq)
		break
	}
	_ = res3

	// --- revoke B1 ----------------------------------------------------------
	membersJSON := runCLI(t, cli, "members", "device-a1", stateA, keyA, gidHex)
	var members []struct {
		LeafIndex  uint32 `json:"leaf_index"`
		Identity   []byte `json:"identity"`
		SigningKey []byte `json:"signature_key"`
	}
	if err := json.Unmarshal([]byte(membersJSON), &members); err != nil {
		t.Fatalf("members: %v", err)
	}
	var b1Leaf uint32
	found := false
	for _, m := range members {
		if string(m.Identity) == "device-b1" {
			b1Leaf = m.LeafIndex
			found = true
		}
	}
	if !found {
		t.Fatalf("B1 leaf not found in %s", membersJSON)
	}
	removeHex := runCLI(t, cli, "remove-member", "device-a1", stateA, keyA, gidHex, fmt.Sprint(b1Leaf))

	wsA2b := h.dial(a2.Token, a2.DeviceID, 0)
	wsB4 := h.dial(b1.Token, b1.DeviceID, h.ackedSeq(b1.DeviceID))
	revokeRes := postMLS(t, h, a1, chatID, "mls_commit", map[string]any{
		"commit_hex": removeHex,
	}, "e2e-revoke-b1")
	deliverCommit(t, h, wsA2b, a2.DeviceID, cli, "device-a2", stateA2, keyA2, gidHex, revokeRes, dir+"/commit")
	// B1 also has the removal commit pending.
	h.drain(NewDispatcher(h.store, h.hub, h.testLogger()), b1.DeviceID)
	// B1 learns about its removal.
	evB4, ok := wsB4.next(3 * time.Second)
	if !ok {
		t.Fatal("B1 did not receive removal commit")
	}
	commitOut, commitErr := processCLI(t, cli, "device-b1", stateB, keyB, gidHex, evB4, dir+"/ct")
	if commitErr != nil || !strings.Contains(commitOut, `"commit"`) {
		t.Fatalf("B1 failed to apply removal commit: %v %s", commitErr, commitOut)
	}

	marker4 := "e2e-secret-4"
	ct4 := encryptCLI(t, cli, "device-a1", stateA, keyA, gidHex, marker4, dir+"/pt4")
	res4 := postMLS(t, h, a1, chatID, "mls_application", map[string]any{
		"ciphertext_hex": ct4,
	}, "e2e-msg-4")
	d = NewDispatcher(h.store, h.hub, h.testLogger())
	h.drain(d, a2.DeviceID)
	h.drain(d, b1.DeviceID)
	evA2b, ok := wsA2b.next(3 * time.Second)
	if !ok {
		t.Fatal("A2 did not receive post-revocation message")
	}
	assertProcessed(t, cli, "device-a2", stateA2, keyA2, gidHex, evA2b, marker4, dir+"/ct")

	evB5, ok := wsB4.next(3 * time.Second)
	if !ok {
		t.Fatal("B1 did not receive post-revocation ciphertext")
	}
	if _, err := processCLI(t, cli, "device-b1", stateB, keyB, gidHex, evB5, dir+"/ct"); err == nil {
		t.Fatal("revoked device decrypted a post-revocation message")
	}
	_ = res4

	// --- confidentiality assertions ----------------------------------------
	for _, marker := range []string{marker1, marker2, marker3, marker4} {
		var n int
		if err := h.pool.QueryRow(ctx, `
			SELECT count(*) FROM messages WHERE payload::text LIKE '%' || $1 || '%'`, marker).Scan(&n); err != nil {
			t.Fatalf("db check: %v", err)
		}
		if n != 0 {
			t.Fatalf("plaintext %q found in PostgreSQL", marker)
		}
		if strings.Contains(h.logBuf.String(), marker) {
			t.Fatalf("plaintext %q found in server logs", marker)
		}
	}

	// API responses must not leak MLS state or key material.
	var payloadText string
	if err := h.pool.QueryRow(ctx, `SELECT payload::text FROM messages ORDER BY created_at LIMIT 1`).Scan(&payloadText); err != nil {
		t.Fatalf("payload: %v", err)
	}
	if strings.Contains(payloadText, "private") || strings.Contains(payloadText, "welcome_hex") {
		t.Fatalf("unexpected key material in stored payload: %s", payloadText)
	}
}

// --- helpers ---------------------------------------------------------------

func (h *harness) testLogger() *slog.Logger {
	return slog.New(slog.NewTextHandler(io.MultiWriter(os.Stderr, h.logBuf), &slog.HandlerOptions{Level: slog.LevelWarn}))
}

// ackedSeq reads the durable cursor, which is the only safe value for a
// reconnect: a local variable can lag behind an asynchronous ACK.
func (h *harness) ackedSeq(deviceID string) int64 {
	var seq int64
	if err := h.pool.QueryRow(context.Background(),
		`SELECT last_acked_seq FROM devices WHERE id=$1`, deviceID).Scan(&seq); err != nil {
		h.t.Fatalf("acked seq: %v", err)
	}
	return seq
}

func ackAndWait(t *testing.T, h *harness, ws *wsClient, deviceID string, seq int64) {
	t.Helper()
	// The ACK frame is still sent over WS (covered by the dedicated delivery
	// tests). For the E2E test we also persist the cursor through the engine so
	// the deterministic reconnect cursor does not depend on WS frame timing.
	ws.ack(seq)
	var userID string
	if err := h.pool.QueryRow(context.Background(), `SELECT user_id FROM devices WHERE id=$1`, deviceID).Scan(&userID); err != nil {
		t.Fatalf("device user: %v", err)
	}
	if err := h.engine.Ack(context.Background(), Claims{UserID: userID, DeviceID: deviceID}, seq); err != nil {
		t.Fatalf("ack: %v", err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if h.ackedSeq(deviceID) >= seq {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("ack not persisted: device=%s seq=%d current=%d logs=%s", deviceID, seq, h.ackedSeq(deviceID), h.logBuf.String())
}

func restartServer(t *testing.T, h *harness) {
	t.Helper()
	h.srv.Close()
	log := h.testLogger()
	engine := NewEngine(h.store, log)
	hub := NewHub(log)
	api := NewAPI(engine, hub, h.secret, true, log)
	h.engine = engine
	h.hub = hub
	h.api = api
	h.srv = httptest.NewServer(api.Handler())
	t.Cleanup(func() { h.srv.Close() })
}

func runCLI(t *testing.T, cli string, args ...string) string {
	t.Helper()
	out, err := exec.Command(cli, args...).CombinedOutput()
	if err != nil {
		t.Fatalf("cli %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func processCLI(t *testing.T, cli, identity, state, key, gidHex string, ev Envelope, ctPath string) (string, error) {
	t.Helper()
	var payload struct {
		Payload struct {
			CiphertextHex string `json:"ciphertext_hex"`
			CommitHex     string `json:"commit_hex"`
		} `json:"payload"`
	}
	if err := json.Unmarshal(ev.Payload, &payload); err != nil {
		return "", fmt.Errorf("event payload: %w", err)
	}
	raw := payload.Payload.CiphertextHex
	if raw == "" {
		raw = payload.Payload.CommitHex
	}
	if raw == "" {
		return "", fmt.Errorf("event has neither ciphertext nor commit")
	}
	if err := os.WriteFile(ctPath, mustHex(t, raw), 0o600); err != nil {
		return "", err
	}
	out, err := exec.Command(cli, "process", identity, state, key, gidHex, ctPath).CombinedOutput()
	if err != nil {
		return string(out), err
	}
	return string(out), nil
}

func assertProcessed(t *testing.T, cli, identity, state, key, gidHex string, ev Envelope, marker, ctPath string) {
	t.Helper()
	out, err := processCLI(t, cli, identity, state, key, gidHex, ev, ctPath)
	if err != nil {
		t.Fatalf("process: %v\n%s", err, out)
	}
	var res struct {
		Kind         string `json:"kind"`
		PlaintextHex string `json:"plaintext_hex"`
	}
	if err := json.Unmarshal([]byte(out), &res); err != nil {
		t.Fatalf("process json: %v (%s)", err, out)
	}
	if res.Kind != "application" {
		t.Fatalf("kind = %s", res.Kind)
	}
	if string(mustHex(t, res.PlaintextHex)) != marker {
		t.Fatalf("plaintext = %q, want %q", mustHex(t, res.PlaintextHex), marker)
	}
}

func encryptCLI(t *testing.T, cli, identity, state, key, gidHex, plaintext, ptPath string) string {
	t.Helper()
	if err := os.WriteFile(ptPath, []byte(plaintext), 0o600); err != nil {
		t.Fatal(err)
	}
	out := runCLI(t, cli, "encrypt", identity, state, key, gidHex, ptPath, ptPath+".ct")
	_ = out
	data, err := os.ReadFile(ptPath + ".ct")
	if err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(data)
}

type cliAddResult struct {
	CommitHex  string `json:"commit_hex"`
	WelcomeHex string `json:"welcome_hex"`
	Epoch      uint64 `json:"epoch"`
}

func addMember(t *testing.T, cli, identity, state, key, gidHex, kpPath string) cliAddResult {
	t.Helper()
	out := runCLI(t, cli, "add-member", identity, state, key, gidHex, kpPath)
	var res cliAddResult
	if err := json.Unmarshal([]byte(out), &res); err != nil {
		t.Fatalf("add-member json: %v (%s)", err, out)
	}
	return res
}

func postMLS(t *testing.T, h *harness, dev SeedEnv, chatID, kind string, payload map[string]any, clientMsgID string) SendResult {
	t.Helper()
	body, _ := json.Marshal(map[string]any{
		"client_msg_id": uuid.NewSHA1(uuid.NameSpaceOID, []byte(clientMsgID)).String(),
		"type":          kind,
		"payload":       payload,
	})
	req, _ := http.NewRequest(http.MethodPost, h.srv.URL+"/poc/v1/chats/"+chatID+"/messages", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+dev.Token)
	req.Header.Set("X-Device-Id", dev.DeviceID)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("post: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		raw, _ := io.ReadAll(resp.Body)
		t.Fatalf("post status %d: %s", resp.StatusCode, raw)
	}
	var res SendResult
	if err := json.NewDecoder(resp.Body).Decode(&res); err != nil {
		t.Fatalf("post decode: %v", err)
	}
	return res
}

func deliverAndProcess(t *testing.T, h *harness, ws *wsClient, deviceID, cli, identity, state, key, gidHex string, res SendResult, marker, ctPath string) int64 {
	t.Helper()
	d := NewDispatcher(h.store, h.hub, h.testLogger())
	h.drain(d, deviceID)
	ev, ok := ws.next(5 * time.Second)
	if !ok {
		t.Fatal("event not delivered")
	}
	assertProcessed(t, cli, identity, state, key, gidHex, ev, marker, ctPath)
	ackAndWait(t, h, ws, deviceID, ev.Seq)
	return ev.Seq
}

func deliverCommit(t *testing.T, h *harness, ws *wsClient, deviceID, cli, identity, state, key, gidHex string, res SendResult, ctPath string) int64 {
	t.Helper()
	d := NewDispatcher(h.store, h.hub, h.testLogger())
	h.drain(d, deviceID)
	ev, ok := ws.next(5 * time.Second)
	if !ok {
		t.Fatal("commit not delivered")
	}
	out, err := processCLI(t, cli, identity, state, key, gidHex, ev, ctPath)
	if err != nil {
		t.Fatalf("process commit: %v\n%s", err, out)
	}
	if !strings.Contains(out, `"commit"`) {
		t.Fatalf("expected commit result, got %s", out)
	}
	ackAndWait(t, h, ws, deviceID, ev.Seq)
	return ev.Seq
}

func writeHex(t *testing.T, path, h string) {
	t.Helper()
	if err := os.WriteFile(path, mustHex(t, h), 0o600); err != nil {
		t.Fatal(err)
	}
}

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatalf("hex: %v", err)
	}
	return b
}
