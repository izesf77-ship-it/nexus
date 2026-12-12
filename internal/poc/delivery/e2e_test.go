package delivery

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

// ---------------------------------------------------------------------------
// End-to-end harness: real Go HTTP/WS + PostgreSQL + independent Rust clients.
//
// The Rust side is driven process-per-operation through nexus-crypto-cli, one
// invocation per MLS operation, exactly like a mobile app that can be killed
// between any two calls. Every client owns its own encrypted state file, so a
// passing decryption proves both sides really ran MLS (the Go server only ever
// sees opaque bytes).
//
// Two server setups are exercised:
//   * TestE2E_Go_Postgres_WS_MLS and friends run an in-process httptest server
//     over real loopback HTTP and WebSocket. The test can restart the server
//     deterministically (new Hub/API over the same PostgreSQL) which is not
//     possible with an external process.
//   * TestE2E_RealPocServerProcess runs the actual cmd/poc-delivery binary as a
//     child process, including a real process restart, to prove the shipped
//     server path (not just the package) works.
// ---------------------------------------------------------------------------

const e2eSecret = "test-secret" // matches newHarness()'s HMAC secret

var e2eFileSeq atomic.Int64

// cliAddResult mirrors `nexus-crypto-cli add-member` JSON.
type cliAddResult struct {
	CommitHex  string `json:"commit_hex"`
	WelcomeHex string `json:"welcome_hex"`
	Epoch      uint64 `json:"epoch"`
}

// cliProcessed mirrors `nexus-crypto-cli process` JSON.
type cliProcessed struct {
	Kind         string `json:"kind"`
	PlaintextHex string `json:"plaintext_hex"`
	Epoch        uint64 `json:"epoch"`
}

// cliMember mirrors one entry of `nexus-crypto-cli members` JSON.
type cliMember struct {
	LeafIndex  uint32 `json:"leaf_index"`
	Identity   []byte `json:"identity"`
	SigningKey []byte `json:"signing_key"`
}

// mlsNode is one independent client: a server-side device (for delivery) and
// its own encrypted MLS state file plus master key (for E2EE).
type mlsNode struct {
	identity string
	state    string
	keyHex   string
	dev      SeedEnv
}

// mlsE2E holds one database, one Go server and a directory of Rust clients.
type mlsE2E struct {
	t      *testing.T
	h      *harness
	cli    string
	dir    string
	alice  string
	bob    string
	chatID string
	gidHex string
	posts  int // successful (201) sends, for a final no-duplicate invariant
	nodes  []*mlsNode
}

func e2eCLI(t *testing.T) string {
	t.Helper()
	cli := os.Getenv("NEXUS_CRYPTO_CLI")
	if cli == "" {
		t.Skip("NEXUS_CRYPTO_CLI is not set; build with: cargo build -p nexus-crypto --bin nexus-crypto-cli")
	}
	return cli
}

// newMLSE2E creates the database, server, users and chat. Clients are created
// afterwards with newNode/newStateNode so each test controls its own flow.
func newMLSE2E(t *testing.T) *mlsE2E {
	t.Helper()
	cli := e2eCLI(t)
	h := newHarness(t)
	ctx := context.Background()

	alice, err := h.store.CreateUser(ctx, "Alice")
	if err != nil {
		t.Fatalf("user: %v", err)
	}
	bob, err := h.store.CreateUser(ctx, "Bob")
	if err != nil {
		t.Fatalf("user: %v", err)
	}
	chatID, err := h.store.CreateDirectChat(ctx, alice, bob)
	if err != nil {
		t.Fatalf("chat: %v", err)
	}
	return &mlsE2E{
		t:      t,
		h:      h,
		cli:    cli,
		dir:    t.TempDir(),
		alice:  alice,
		bob:    bob,
		chatID: chatID,
		gidHex: hex.EncodeToString([]byte(chatID)),
	}
}

// newNode creates a server device *and* an independent Rust client state file
// with its own master key.
func (e *mlsE2E) newNode(userID, platform, name, identity string) *mlsNode {
	e.t.Helper()
	n := e.newStateNode(identity)
	e.registerDevice(n, userID, platform, name)
	return n
}

// newStateNode creates only the Rust state file and key package material; the
// delivery device is registered later with registerDevice. This models a device
// that is prepared for an Add before the server knows about it.
func (e *mlsE2E) newStateNode(identity string) *mlsNode {
	e.t.Helper()
	key := strings.Repeat(fmt.Sprintf("%02x", len(e.nodes)+11), 32)
	state := filepath.Join(e.dir, identity+".state")
	runCLI(e.t, e.cli, "create", identity, state, key)
	n := &mlsNode{identity: identity, state: state, keyHex: key}
	e.nodes = append(e.nodes, n)
	return n
}

func (e *mlsE2E) registerDevice(n *mlsNode, userID, platform, name string) {
	e.t.Helper()
	dev, err := NewDevice(context.Background(), e.h.store, e.h.secret, userID, platform, name)
	if err != nil {
		e.t.Fatalf("device: %v", err)
	}
	n.dev = dev
}

func (e *mlsE2E) keyPackage(n *mlsNode) string {
	return rustKeyPackage(e.t, e.cli, n)
}

func (e *mlsE2E) createGroup(n *mlsNode) uint64 {
	return rustCreateGroup(e.t, e.cli, n, e.gidHex)
}

func (e *mlsE2E) addMember(n *mlsNode, kpPath string) cliAddResult {
	return rustAddMember(e.t, e.cli, n, e.gidHex, kpPath)
}

func (e *mlsE2E) join(n *mlsNode, welcomeHex string) uint64 {
	return rustJoin(e.t, e.cli, n, e.gidHex, welcomeHex)
}

func (e *mlsE2E) encrypt(n *mlsNode, plaintext string) string {
	return rustEncrypt(e.t, e.cli, n, e.gidHex, plaintext)
}

func (e *mlsE2E) process(n *mlsNode, ev Envelope) (cliProcessed, string, error) {
	e.t.Helper()
	return rustProcess(e.t, e.cli, n, e.gidHex, eventMLSBytes(e.t, ev))
}

func (e *mlsE2E) members(n *mlsNode) []cliMember {
	return rustMembers(e.t, e.cli, n, e.gidHex)
}

func (e *mlsE2E) leafOf(n *mlsNode, identity string) uint32 {
	e.t.Helper()
	for _, m := range e.members(n) {
		if string(m.Identity) == identity {
			return m.LeafIndex
		}
	}
	e.t.Fatalf("%s: identity %q not in roster", n.identity, identity)
	return 0
}

func (e *mlsE2E) removeMember(n *mlsNode, leaf uint32) string {
	return rustRemoveMember(e.t, e.cli, n, e.gidHex, leaf)
}

func (e *mlsE2E) claims(n *mlsNode) Claims {
	return Claims{UserID: n.dev.UserID, DeviceID: n.dev.DeviceID}
}

// post sends one MLS envelope over real HTTP. Returns the status so callers can
// assert both the created (201) and the idempotent-replay (200) behavior.
func (e *mlsE2E) post(n *mlsNode, kind string, payload map[string]any, clientMsgID string) (int, SendResult) {
	e.t.Helper()
	status, res, raw := postMessageRequest(e.t, e.h.srv.URL, n.dev.Token, n.dev.DeviceID, e.chatID, kind, payload, clientMsgID)
	if status == http.StatusCreated {
		e.posts++
	}
	_ = raw
	return status, res
}

func (e *mlsE2E) postExpect(n *mlsNode, want int, kind string, payload map[string]any, clientMsgID string) SendResult {
	e.t.Helper()
	status, res := e.post(n, kind, payload, clientMsgID)
	if status != want {
		e.t.Fatalf("post %s %q: status = %d, want %d", kind, clientMsgID, status, want)
	}
	return res
}

// sendApplication encrypts with the Rust client and stores the ciphertext via
// the Go server. Returns the stored message and the ciphertext hex.
func (e *mlsE2E) sendApplication(n *mlsNode, marker, clientMsgID string) (SendResult, string) {
	e.t.Helper()
	ct := e.encrypt(n, marker)
	res := e.postExpect(n, http.StatusCreated, "mls_application", map[string]any{"ciphertext_hex": ct}, clientMsgID)
	return res, ct
}

func (e *mlsE2E) postCommit(n *mlsNode, commitHex, clientMsgID string) SendResult {
	e.t.Helper()
	return e.postExpect(n, http.StatusCreated, "mls_commit", map[string]any{"commit_hex": commitHex}, clientMsgID)
}

// pending is the number of events the device has not acknowledged yet; it is
// also exactly the number of events a WebSocket/REST sync with the durable
// cursor will replay. Receipt frames are included: they are events too.
func (e *mlsE2E) pending(n *mlsNode) int {
	return e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND acked_at IS NULL`, n.dev.DeviceID)
}

// pendingMLS counts only unacknowledged MLS envelopes. Since the socket ACK
// path now fans out chat.delivered receipts, a device queue can interleave MLS
// envelopes with receipt frames; MLS-level assertions must not count receipts.
func (e *mlsE2E) pendingMLS(n *mlsNode) int {
	return e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND acked_at IS NULL AND type='message.new'`, n.dev.DeviceID)
}

// filterMLS keeps only MLS envelopes from a sync/replay list.
func filterMLS(events []Envelope) []Envelope {
	out := make([]Envelope, 0, len(events))
	for _, ev := range events {
		if ev.Type == "message.new" {
			out = append(out, ev)
		}
	}
	return out
}

// dial opens a WebSocket at the device's durable ACK cursor and replays whatever
// it missed, exactly like a client reconnecting after a drop.
func (e *mlsE2E) dial(n *mlsNode) *wsClient {
	e.t.Helper()
	count := e.pending(n)
	since := e.h.ackedSeq(n.dev.DeviceID)
	ws := e.h.dial(n.dev.Token, n.dev.DeviceID, since)
	e.flush(ws, n, count)
	return ws
}

// replayItem is what a replayed event looked like to the MLS client.
type replayItem struct {
	Kind      string // "application", "proposal", "commit" or "error"
	Epoch     uint64
	Plaintext string
	Err       string
}

func (i replayItem) String() string {
	switch i.Kind {
	case "error":
		return "error(" + i.Err + ")"
	case "application":
		return fmt.Sprintf("application(%q)", i.Plaintext)
	default:
		return fmt.Sprintf("%s(epoch=%d)", i.Kind, i.Epoch)
	}
}

func formatReplay(items []replayItem) string {
	parts := make([]string, len(items))
	for i, it := range items {
		parts[i] = it.String()
	}
	return "[" + strings.Join(parts, ", ") + "]"
}

// flush applies exactly count recovered events in delivery order and ACKs each
// one. Events the group cannot apply (a stale commit that was replayed, an
// old-epoch ciphertext for a device added later) are recorded as errors and
// acknowledged: the client ignores stale protocol state, but it must never
// skip an event silently without leaving a trace.
//
// The replay range may also contain chat.delivered frames: every socket ACK now
// fans out delivery receipts to the other member devices, so receipts are
// interleaved with MLS envelopes. They are acknowledged like any other event
// (a receipt row has chat_seq = NULL, so ACKing it cannot fan out another
// receipt) and are not returned as MLS replay items.
func (e *mlsE2E) flush(ws *wsClient, n *mlsNode, count int) []replayItem {
	e.t.Helper()
	items := make([]replayItem, 0, count)
	for i := 0; i < count; i++ {
		ev := e.nextEvent(ws, 5*time.Second)
		if ev.Type != "message.new" {
			e.ack(ws, n, ev.Seq)
			continue
		}
		res, out, err := e.process(n, ev)
		item := replayItem{}
		if err != nil {
			item.Kind = "error"
			item.Err = out
		} else {
			item.Kind = res.Kind
			item.Epoch = res.Epoch
			if res.PlaintextHex != "" {
				item.Plaintext = string(mustHex(e.t, res.PlaintextHex))
			}
		}
		e.ack(ws, n, ev.Seq)
		items = append(items, item)
	}
	return items
}

// reconnect re-opens the socket and replays missed events through WS sync.
func (e *mlsE2E) reconnect(n *mlsNode) (*wsClient, []replayItem) {
	e.t.Helper()
	count := e.pending(n)
	since := e.h.ackedSeq(n.dev.DeviceID)
	ws := e.h.dial(n.dev.Token, n.dev.DeviceID, since)
	return ws, e.flush(ws, n, count)
}

func (e *mlsE2E) nextEvent(ws *wsClient, timeout time.Duration) Envelope {
	e.t.Helper()
	ev, ok := ws.next(timeout)
	if !ok {
		e.t.Fatalf("no event delivered within %s (device offline / dispatcher stalled?)", timeout)
	}
	return ev
}

// nextMLSEvent returns the next MLS envelope, skipping and ACKing any
// non-MLS control frames that precede it. Since the socket ACK path produces
// chat.delivered receipts for the other devices of the chat, an MLS wait can
// legitimately see receipt frames first; they must not be parsed as messages.
func (e *mlsE2E) nextMLSEvent(ws *wsClient, n *mlsNode) Envelope {
	e.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			e.t.Fatalf("%s: no MLS envelope delivered within 5s", n.identity)
		}
		ev := e.nextEvent(ws, remaining)
		if ev.Type == "message.new" {
			if ct, commit := eventMLSHex(e.t, ev); ct == "" && commit == "" {
				e.t.Fatalf("%s: message.new event carries neither ciphertext_hex nor commit_hex: %s", n.identity, ev.Payload)
			}
			return ev
		}
		// chat.delivered (or a future non-MLS control event): acknowledge it.
		// Receipt rows have chat_seq = NULL, so this ACK fans out no new receipt.
		e.ack(ws, n, ev.Seq)
	}
}

// dispatchAll pushes queued events to the listed (live) devices.
func (e *mlsE2E) dispatchAll(nodes ...*mlsNode) {
	e.t.Helper()
	d := NewDispatcher(e.h.store, e.h.hub, e.h.testLogger())
	for _, n := range nodes {
		e.h.drain(d, n.dev.DeviceID)
	}
}

// ack acknowledges over the real WebSocket and waits until the durable cursor in
// PostgreSQL reflects it (ACKs are asynchronous by design).
func (e *mlsE2E) ack(ws *wsClient, n *mlsNode, seq int64) {
	e.t.Helper()
	ws.ack(seq)
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if e.h.ackedSeq(n.dev.DeviceID) >= seq {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	logs := e.h.logBuf.String()
	if len(logs) > 2000 {
		logs = logs[len(logs)-2000:]
	}
	e.t.Fatalf("WS ACK not persisted: device=%s seq=%d last_acked=%d pending=%d server_logs=%s",
		n.dev.DeviceID, seq, e.h.ackedSeq(n.dev.DeviceID), e.pending(n), logs)
}

// deliverApplication waits for the next queued MLS event, proves it decrypts to
// the expected plaintext, and acknowledges it.
func (e *mlsE2E) deliverApplication(ws *wsClient, n *mlsNode, marker string) Envelope {
	e.t.Helper()
	e.dispatchAll(n)
	ev := e.nextMLSEvent(ws, n)
	res, out, err := e.process(n, ev)
	if err != nil {
		e.t.Fatalf("%s failed to decrypt: %v\n%s", n.identity, err, out)
	}
	if res.Kind != "application" {
		e.t.Fatalf("%s event kind = %q, want application (%s)", n.identity, res.Kind, out)
	}
	if got := string(mustHex(e.t, res.PlaintextHex)); got != marker {
		e.t.Fatalf("%s plaintext = %q, want %q", n.identity, got, marker)
	}
	e.ack(ws, n, ev.Seq)
	return ev
}

// deliverCommit waits for the next queued MLS event, applies the commit and
// returns the epoch both sides must agree on.
func (e *mlsE2E) deliverCommit(ws *wsClient, n *mlsNode) (Envelope, uint64) {
	e.t.Helper()
	e.dispatchAll(n)
	ev := e.nextMLSEvent(ws, n)
	res, out, err := e.process(n, ev)
	if err != nil {
		e.t.Fatalf("%s failed to apply commit: %v\n%s", n.identity, err, out)
	}
	if res.Kind != "commit" {
		e.t.Fatalf("%s event kind = %q, want commit (%s)", n.identity, res.Kind, out)
	}
	e.ack(ws, n, ev.Seq)
	return ev, res.Epoch
}

// receiptPayload is the body of a chat.delivered event.
type receiptPayload struct {
	ChatID      string `json:"chat_id"`
	UserID      string `json:"user_id"`
	Seq         int64  `json:"seq"`
	DeliveredAt string `json:"delivered_at"`
}

// expectReceipt waits for the delivery receipt of chatSeq on the sender's live
// socket, validates its shape, and acknowledges it. Receipt frames are a real
// part of the protocol now: they must be consumed, not ignored forever.
func (e *mlsE2E) expectReceipt(ws *wsClient, n *mlsNode, chatSeq int64, deliveredByUserID string) Envelope {
	e.t.Helper()
	e.dispatchAll(n)
	ev := e.nextEvent(ws, 5*time.Second)
	if ev.Type != "chat.delivered" {
		e.t.Fatalf("%s: event type = %q, want chat.delivered (receipt for chat_seq %d)", n.identity, ev.Type, chatSeq)
	}
	var receipt receiptPayload
	if err := json.Unmarshal(ev.Payload, &receipt); err != nil {
		e.t.Fatalf("receipt payload: %v (%s)", err, ev.Payload)
	}
	if receipt.ChatID != e.chatID || receipt.UserID != deliveredByUserID || receipt.Seq != chatSeq || receipt.DeliveredAt == "" {
		e.t.Fatalf("receipt payload = %+v, want chat %s user %s seq %d", receipt, e.chatID, deliveredByUserID, chatSeq)
	}
	e.ack(ws, n, ev.Seq)
	return ev
}

// expectRejected proves MLS refused an event (duplicate/conflicting commit or a
// replay) and records the exact error. The event is still acknowledged so the
// test cursor keeps moving: a stale protocol message is dropped, never merged.
func (e *mlsE2E) expectRejected(ws *wsClient, n *mlsNode, what string) string {
	e.t.Helper()
	e.dispatchAll(n)
	ev := e.nextMLSEvent(ws, n)
	_, out, err := e.process(n, ev)
	if err == nil {
		e.t.Fatalf("%s: %s was ACCEPTED by MLS, expected rejection\n%s", n.identity, what, out)
	}
	e.ack(ws, n, ev.Seq)
	e.t.Logf("%s rejected %s: %s", n.identity, what, out)
	return out
}

// twoParty creates A1+B1, establishes the MLS group at epoch 1 and returns B1's
// live WebSocket.
func (e *mlsE2E) twoParty() (a1, b1 *mlsNode, wsB *wsClient) {
	e.t.Helper()
	a1 = e.newNode(e.alice, "ios", "A1", "device-a1")
	b1 = e.newNode(e.bob, "android", "B1", "device-b1")
	if epoch := e.createGroup(a1); epoch != 0 {
		e.t.Fatalf("create-group epoch = %d, want 0", epoch)
	}
	add := e.addMember(a1, e.keyPackage(b1))
	if add.Epoch != 1 {
		e.t.Fatalf("add-member epoch = %d, want 1", add.Epoch)
	}
	if got := e.join(b1, add.WelcomeHex); got != add.Epoch {
		e.t.Fatalf("B1 joined at epoch %d, A1 committed epoch %d (epoch disagreement)", got, add.Epoch)
	}
	wsB = e.dial(b1)
	return a1, b1, wsB
}

// ---------------------------------------------------------------------------
// Test 1: the full two-client scenario
// ---------------------------------------------------------------------------

// TestE2E_Go_Postgres_WS_MLS is the Stage 3 end-to-end test: Go HTTP/WS +
// PostgreSQL + persistent Rust MLS core (separate process per operation). It
// requires NEXUS_TEST_DATABASE_URL (exclusive database) and NEXUS_CRYPTO_CLI.
func TestE2E_Go_Postgres_WS_MLS(t *testing.T) {
	e := newMLSE2E(t)
	ctx := context.Background()
	a1 := e.newNode(e.alice, "ios", "A1", "device-a1")
	b1 := e.newNode(e.bob, "android", "B1", "device-b1")

	// --- two independent clients with separate encrypted state files --------
	if a1.state == b1.state {
		t.Fatal("A1 and B1 share one state file")
	}
	for _, n := range []*mlsNode{a1, b1} {
		raw, err := os.ReadFile(n.state)
		if err != nil || len(raw) == 0 {
			t.Fatalf("state file %s missing or empty: %v", n.state, err)
		}
		// The container must be the encrypted NXMS format, not plaintext.
		if !bytes.HasPrefix(raw, []byte("NXMS")) {
			t.Fatalf("state file %s is not the encrypted NXMS container", n.state)
		}
	}
	// A state file is bound to exactly one identity and one master key: MLS
	// state cannot be silently shared or opened with the wrong key.
	if out, err := runCLIError(t, e.cli, "members", b1.identity, a1.state, a1.keyHex, e.gidHex); err == nil {
		t.Fatalf("B1 identity opened A1's state file: %s", out)
	}
	if out, err := runCLIError(t, e.cli, "members", a1.identity, a1.state, b1.keyHex, e.gidHex); err == nil {
		t.Fatalf("B1's key opened A1's state file: %s", out)
	}

	// --- group creation -----------------------------------------------------
	if epoch := e.createGroup(a1); epoch != 0 {
		t.Fatalf("create-group epoch = %d, want 0", epoch)
	}
	if n := len(e.members(a1)); n != 1 {
		t.Fatalf("roster after create-group = %d, want 1", n)
	}
	kpB := e.keyPackage(b1)
	addB := e.addMember(a1, kpB)
	if addB.Epoch != 1 {
		t.Fatalf("add-member epoch = %d, want 1", addB.Epoch)
	}
	// Epoch agreement: processing the Welcome lands B1 on exactly the epoch A1
	// committed, otherwise the group secret would differ.
	if got := e.join(b1, addB.WelcomeHex); got != addB.Epoch {
		t.Fatalf("B1 joined at epoch %d, A1 committed epoch %d (epoch disagreement)", got, addB.Epoch)
	}
	if n := len(e.members(b1)); n != 2 {
		t.Fatalf("B1 roster after join = %d, want 2", n)
	}

	// --- message 1: A1 encrypts -> HTTP server -> WS -> B1 decrypts ---------
	wsB := e.h.dial(b1.dev.Token, b1.dev.DeviceID, e.h.ackedSeq(b1.dev.DeviceID))
	if n := e.pending(b1); n != 0 {
		t.Fatalf("B1 has %d pending events before the first message", n)
	}
	// The sender keeps its own socket open: B1's ACK produces the delivery
	// receipt here (chat.delivered), so the sender device must be reachable.
	wsA := e.dial(a1)
	marker1 := "e2e-secret-1"
	res1, ct1 := e.sendApplication(a1, marker1, "e2e-msg-1")
	ev1 := e.deliverApplication(wsB, b1, marker1)
	if got := e.h.ackedSeq(b1.dev.DeviceID); got != ev1.Seq {
		t.Fatalf("durable ACK cursor = %d, want %d", got, ev1.Seq)
	}
	if n := e.pending(b1); n != 0 {
		t.Fatalf("B1 still has %d unacked events after ACK", n)
	}

	// --- ACK + delivery receipts (real socket path) -------------------------
	// B1 acknowledged over the WebSocket. AckWithReceipts must (a) move the
	// per-chat marker in the same transaction and (b) queue chat.delivered for
	// the other member devices — which deliberately includes the sender: telling
	// the sender is the whole point of the receipt.
	if n := e.h.count(`SELECT count(*) FROM delivery_state WHERE chat_id=$1 AND user_id=$2 AND delivered_seq >= $3`,
		e.chatID, e.bob, res1.ChatSeq); n != 1 {
		t.Fatalf("delivery_state row for Bob after socket ACK = %d, want 1", n)
	}
	// The acking device must NOT receive a receipt for its own ACK...
	if n := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, b1.dev.DeviceID); n != 0 {
		t.Fatalf("acking device B1 received %d self-receipts, want 0", n)
	}
	// ...but the sender's device must receive exactly one. That row is the
	// delivery receipt for B1's ACK, not a self-delivery of A1's own message.
	if n := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='message.new'`, a1.dev.DeviceID); n != 0 {
		t.Fatalf("sender device received %d copies of its own message, want 0", n)
	}
	if n := e.h.count(`SELECT count(*) FROM device_outbox
		WHERE device_id=$1 AND type='chat.delivered' AND payload->>'seq' = $2`, a1.dev.DeviceID, fmt.Sprint(res1.ChatSeq)); n != 1 {
		t.Fatalf("sender delivery receipts for chat_seq %d = %d, want 1", res1.ChatSeq, n)
	}
	evReceipt1 := e.expectReceipt(wsA, a1, res1.ChatSeq, e.bob)
	if strings.Contains(string(evReceipt1.Payload), marker1) {
		t.Fatal("delivery receipt leaked the message plaintext")
	}

	// --- idempotent resend: the same client_msg_id must not duplicate --------
	msgsBefore := e.h.count(`SELECT count(*) FROM messages`)
	outboxBefore := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1`, b1.dev.DeviceID)
	receiptsBefore := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, a1.dev.DeviceID)
	for i := 0; i < 2; i++ {
		status, dup := e.post(a1, "mls_application", map[string]any{"ciphertext_hex": ct1}, "e2e-msg-1")
		if status != http.StatusOK {
			t.Fatalf("resend #%d status = %d, want 200 (idempotent replay)", i+1, status)
		}
		if !dup.Duplicate || dup.MessageID != res1.MessageID || dup.ChatSeq != res1.ChatSeq {
			t.Fatalf("resend #%d result = %+v, want duplicate of %+v", i+1, dup, res1)
		}
	}
	if got := e.h.count(`SELECT count(*) FROM messages`); got != msgsBefore {
		t.Fatalf("idempotent resend created a second message row: %d -> %d", msgsBefore, got)
	}
	if got := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1`, b1.dev.DeviceID); got != outboxBefore {
		t.Fatalf("idempotent resend queued a duplicate delivery: %d -> %d", outboxBefore, got)
	}
	if got := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, a1.dev.DeviceID); got != receiptsBefore {
		t.Fatalf("idempotent resend queued a duplicate receipt: %d -> %d", receiptsBefore, got)
	}
	if n := e.pendingMLS(b1); n != 0 {
		t.Fatalf("B1 has %d unacked MLS events after the idempotent resend", n)
	}

	// --- second message: the receipt also comes from the socket ACK path ----
	marker2 := "e2e-secret-2"
	res2, _ := e.sendApplication(a1, marker2, "e2e-msg-2")
	ev2 := e.deliverApplication(wsB, b1, marker2)
	if n := e.h.count(`SELECT count(*) FROM delivery_state WHERE chat_id=$1 AND user_id=$2 AND delivered_seq >= $3`,
		e.chatID, e.bob, res2.ChatSeq); n != 1 {
		t.Fatalf("delivery_state for chat_seq %d = %d, want 1", res2.ChatSeq, n)
	}
	evReceipt2 := e.expectReceipt(wsA, a1, res2.ChatSeq, e.bob)
	if strings.Contains(string(evReceipt2.Payload), marker2) {
		t.Fatal("delivery receipt leaked the message plaintext")
	}
	// A repeated ACK must not tell the sender twice: AckWithReceipts is
	// idempotent and returns no new receipts for an already-acked seq.
	again, err := e.h.engine.AckWithReceipts(ctx, e.claims(b1), ev2.Seq)
	if err != nil {
		t.Fatalf("repeated ack: %v", err)
	}
	if len(again) != 0 {
		t.Fatalf("repeated ack produced receipts: %+v", again)
	}
	if n := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, a1.dev.DeviceID); n != 2 {
		t.Fatalf("sender received %d delivery receipts, want 2 (one per message)", n)
	}

	// --- server restart: durable MLS state and outbox continue --------------
	restartServer(t, e.h)
	wsB = e.dial(b1)
	marker3 := "e2e-secret-3"
	res3, _ := e.sendApplication(a1, marker3, "e2e-msg-3")
	_ = e.deliverApplication(wsB, b1, marker3)
	_ = res3

	// --- second device of the same user (A2) --------------------------------
	a2 := e.newNode(e.alice, "ios", "A2", "device-a2")
	kpA2 := e.keyPackage(a2)
	addA2 := e.addMember(a1, kpA2)
	if addA2.Epoch != addB.Epoch+1 {
		t.Fatalf("add A2 epoch = %d, want %d", addA2.Epoch, addB.Epoch+1)
	}
	e.postCommit(a1, addA2.CommitHex, "e2e-add-a2")
	_, commitEpoch := e.deliverCommit(wsB, b1)
	if commitEpoch != addA2.Epoch {
		t.Fatalf("B1 applied A2 commit at epoch %d, A1 committed epoch %d (epoch disagreement)", commitEpoch, addA2.Epoch)
	}
	if got := e.join(a2, addA2.WelcomeHex); got != addA2.Epoch {
		t.Fatalf("A2 joined at epoch %d, A1 committed epoch %d (epoch disagreement)", got, addA2.Epoch)
	}
	// A2's server device already existed when the commit was posted, so the
	// stale commit is in its queue. A reconnecting client must ignore it.
	wsA2 := e.dial(a2)
	if n := len(e.members(a2)); n != 3 {
		t.Fatalf("A2 roster = %d, want 3", n)
	}

	// Both B1 and A2 decrypt the same ciphertext independently (multi-device
	// fan-out: one message row, one event per recipient device).
	marker4 := "e2e-secret-4"
	res4, _ := e.sendApplication(a1, marker4, "e2e-msg-4")
	e.dispatchAll(b1, a2)
	evB4 := e.nextMLSEvent(wsB, b1)
	if res, out, err := e.process(b1, evB4); err != nil || res.Kind != "application" {
		t.Fatalf("B1 failed on multi-device message: %v (%s)", err, out)
	} else if string(mustHex(t, res.PlaintextHex)) != marker4 {
		t.Fatalf("B1 plaintext = %q", mustHex(t, res.PlaintextHex))
	}
	e.ack(wsB, b1, evB4.Seq)
	evA2 := e.nextMLSEvent(wsA2, a2)
	if res, out, err := e.process(a2, evA2); err != nil || res.Kind != "application" {
		t.Fatalf("A2 failed on multi-device message: %v (%s)", err, out)
	} else if string(mustHex(t, res.PlaintextHex)) != marker4 {
		t.Fatalf("A2 plaintext = %q", mustHex(t, res.PlaintextHex))
	}
	e.ack(wsA2, a2, evA2.Seq)
	_ = res4

	// A2 (second device of Alice) is a full sender: A1 and B1 decrypt its turn.
	wsA1 := e.dial(a1)
	marker5 := "e2e-secret-5"
	res5, _ := e.sendApplication(a2, marker5, "e2e-msg-5")
	e.dispatchAll(a1, b1)
	evA1 := e.nextMLSEvent(wsA1, a1)
	if res, out, err := e.process(a1, evA1); err != nil || res.Kind != "application" {
		t.Fatalf("A1 failed to decrypt A2's message: %v (%s)", err, out)
	} else if string(mustHex(t, res.PlaintextHex)) != marker5 {
		t.Fatalf("A1 plaintext = %q", mustHex(t, res.PlaintextHex))
	}
	e.ack(wsA1, a1, evA1.Seq)
	evB5 := e.nextMLSEvent(wsB, b1)
	if res, out, err := e.process(b1, evB5); err != nil || res.Kind != "application" {
		t.Fatalf("B1 failed to decrypt A2's message: %v (%s)", err, out)
	} else if string(mustHex(t, res.PlaintextHex)) != marker5 {
		t.Fatalf("B1 plaintext = %q", mustHex(t, res.PlaintextHex))
	}
	e.ack(wsB, b1, evB5.Seq)
	_ = res5

	// --- WS reconnect with sync recovery ------------------------------------
	// B1, A2 and A1 all drop. While B1 is offline A1 sends an application
	// message, then a commit that advances the epoch, then an application
	// message in the new epoch. Recovery MUST replay them in delivery order or
	// the second application message cannot be decrypted.
	wsB.close()
	wsA2.close()
	wsA1.close()
	b2 := e.newStateNode("device-b2") // Bob's second device, prepared but unregistered
	kpB2 := e.keyPackage(b2)
	marker6 := "e2e-secret-6"
	res6, ct6 := e.sendApplication(a1, marker6, "e2e-msg-6")
	addB2 := e.addMember(a1, kpB2)
	if addB2.Epoch != addA2.Epoch+1 {
		t.Fatalf("add B2 epoch = %d, want %d", addB2.Epoch, addA2.Epoch+1)
	}
	e.postCommit(a1, addB2.CommitHex, "e2e-add-b2")
	e.registerDevice(b2, e.bob, "android", "B2")
	marker7 := "e2e-secret-7"
	res7, _ := e.sendApplication(a1, marker7, "e2e-msg-7")
	_ = res6
	_ = res7

	if got := e.pendingMLS(b1); got != 3 {
		t.Fatalf("B1 pending MLS events while offline = %d, want 3 (message, commit, message)", got)
	}
	if got := e.pendingMLS(b2); got != 1 {
		t.Fatalf("B2 pending MLS events after registration = %d, want 1", got)
	}
	// REST sync is the second recovery path and must return the same MLS range
	// (receipt frames queued for A2 are interleaved and filtered out here).
	ackedA2 := e.h.ackedSeq(a2.dev.DeviceID)
	syncEvents := filterMLS(e.h.sync(a2.dev.Token, a2.dev.DeviceID, ackedA2))
	if len(syncEvents) != 3 {
		t.Fatalf("REST sync for A2 returned %d MLS events, want 3", len(syncEvents))
	}
	if ct, commit := eventMLSHex(t, syncEvents[0]); ct != ct6 || commit != "" {
		t.Fatalf("sync event 0 = ciphertext %q commit %q, want first application", ct, commit)
	}
	if ct, commit := eventMLSHex(t, syncEvents[1]); ct != "" || commit != addB2.CommitHex {
		t.Fatalf("sync event 1 is not the epoch-advancing commit")
	}

	// B1 reconnects at its durable cursor; WS sync replays in order.
	var replayB1 []replayItem
	wsB, replayB1 = e.reconnect(b1)
	if len(replayB1) != 3 {
		t.Fatalf("B1 replayed %d events, want 3: %s", len(replayB1), formatReplay(replayB1))
	}
	if replayB1[0].Kind != "application" || replayB1[0].Plaintext != marker6 {
		t.Fatalf("replay[0] = %s, want application %q", replayB1[0], marker6)
	}
	if replayB1[1].Kind != "commit" || replayB1[1].Epoch != addB2.Epoch {
		t.Fatalf("replay[1] = %s, want commit epoch %d (epoch disagreement)", replayB1[1], addB2.Epoch)
	}
	if replayB1[2].Kind != "application" || replayB1[2].Plaintext != marker7 {
		t.Fatalf("replay[2] = %s, want application %q (ordering lost)", replayB1[2], marker7)
	}
	if got := e.pending(b1); got != 0 {
		t.Fatalf("B1 pending after reconnect = %d, want 0", got)
	}
	if tail := e.h.sync(b1.dev.Token, b1.dev.DeviceID, e.h.ackedSeq(b1.dev.DeviceID)); len(tail) != 0 {
		t.Fatalf("B1 sync after ACK replayed %d events (duplicates)", len(tail))
	}

	// B2 joins from the Welcome and receives the message queued for it.
	if got := e.join(b2, addB2.WelcomeHex); got != addB2.Epoch {
		t.Fatalf("B2 joined at epoch %d, A1 committed epoch %d (epoch disagreement)", got, addB2.Epoch)
	}
	var replayB2 []replayItem
	wsB2, replayB2 := e.reconnect(b2)
	if len(replayB2) != 1 || replayB2[0].Kind != "application" || replayB2[0].Plaintext != marker7 {
		t.Fatalf("B2 replay = %s, want application %q", formatReplay(replayB2), marker7)
	}
	// Drop the socket again: the next phase recovers the removal commit while
	// B2 is offline, and reconnecting over a live connection would exercise the
	// hub's "replace old connection" path instead of sync recovery.
	wsB2.close()

	// A2 (offline through all of this) replays the same range in order.
	var replayA2 []replayItem
	wsA2, replayA2 = e.reconnect(a2)
	if len(replayA2) != 3 {
		t.Fatalf("A2 replayed %d events, want 3: %s", len(replayA2), formatReplay(replayA2))
	}
	if replayA2[0].Plaintext != marker6 || replayA2[1].Epoch != addB2.Epoch || replayA2[2].Plaintext != marker7 {
		t.Fatalf("A2 replay order = %s, want %q, commit %d, %q", formatReplay(replayA2), marker6, addB2.Epoch, marker7)
	}
	wsA2.close()

	// --- revoke B1 ----------------------------------------------------------
	removeEpoch := addB2.Epoch + 1
	b1Leaf := e.leafOf(a1, "device-b1")
	removeHex := e.removeMember(a1, b1Leaf)
	e.postCommit(a1, removeHex, "e2e-revoke-b1")

	// B1 is online and must apply its own removal; A2 and B2 were offline and
	// recover the removal commit through sync replay.
	e.dispatchAll(b1)
	evRevoke := e.nextMLSEvent(wsB, b1)
	resRevoke, outRevoke, err := e.process(b1, evRevoke)
	if err != nil || resRevoke.Kind != "commit" {
		t.Fatalf("B1 failed to apply its removal commit: %v (%s %s)", err, resRevoke.Kind, outRevoke)
	}
	if resRevoke.Epoch != removeEpoch {
		t.Fatalf("B1 removal epoch = %d, want %d (epoch disagreement)", resRevoke.Epoch, removeEpoch)
	}
	e.ack(wsB, b1, evRevoke.Seq)

	var replayA2b, replayB2b []replayItem
	wsA2, replayA2b = e.reconnect(a2)
	if len(replayA2b) != 1 || replayA2b[0].Kind != "commit" || replayA2b[0].Epoch != removeEpoch {
		t.Fatalf("A2 removal replay = %s, want commit epoch %d", formatReplay(replayA2b), removeEpoch)
	}
	wsB2, replayB2b = e.reconnect(b2)
	if len(replayB2b) != 1 || replayB2b[0].Kind != "commit" || replayB2b[0].Epoch != removeEpoch {
		t.Fatalf("B2 removal replay = %s, want commit epoch %d", formatReplay(replayB2b), removeEpoch)
	}

	// --- revoked device cannot read post-revocation traffic -----------------
	marker8 := "e2e-secret-8"
	res8, _ := e.sendApplication(a1, marker8, "e2e-msg-8")
	e.dispatchAll(b1, a2, b2)
	evA2c := e.nextMLSEvent(wsA2, a2)
	if res, out, err := e.process(a2, evA2c); err != nil || res.Kind != "application" {
		t.Fatalf("A2 failed on post-revocation message: %v (%s)", err, out)
	} else if string(mustHex(t, res.PlaintextHex)) != marker8 {
		t.Fatalf("A2 plaintext = %q, want %q", mustHex(t, res.PlaintextHex), marker8)
	}
	e.ack(wsA2, a2, evA2c.Seq)
	evB2c := e.nextMLSEvent(wsB2, b2)
	if res, out, err := e.process(b2, evB2c); err != nil || res.Kind != "application" {
		t.Fatalf("B2 failed on post-revocation message: %v (%s)", err, out)
	} else if string(mustHex(t, res.PlaintextHex)) != marker8 {
		t.Fatalf("B2 plaintext = %q, want %q", mustHex(t, res.PlaintextHex), marker8)
	}
	e.ack(wsB2, b2, evB2c.Seq)
	evB1c := e.nextMLSEvent(wsB, b1)
	if _, out, err := e.process(b1, evB1c); err == nil {
		t.Fatalf("revoked device decrypted post-revocation ciphertext: %s", out)
	} else {
		t.Logf("revoked B1 rejected post-revocation ciphertext as expected: %s", out)
	}
	_ = res8

	// --- confidentiality assertions ----------------------------------------
	markers := []string{marker1, marker2, marker3, marker4, marker5, marker6, marker7, marker8}
	for _, marker := range markers {
		var n int
		if err := e.h.pool.QueryRow(ctx, `
			SELECT count(*) FROM messages WHERE payload::text LIKE '%' || $1 || '%'`, marker).Scan(&n); err != nil {
			t.Fatalf("db check: %v", err)
		}
		if n != 0 {
			t.Fatalf("plaintext %q found in PostgreSQL", marker)
		}
		if strings.Contains(e.h.logBuf.String(), marker) {
			t.Fatalf("plaintext %q found in server logs", marker)
		}
	}
	// The server is a ciphertext relay: one row per 201 send, no duplicates,
	// and every body is MLS framing.
	if got := e.h.count(`SELECT count(*) FROM messages`); got != e.posts {
		t.Fatalf("messages rows = %d, successful sends = %d", got, e.posts)
	}
	if got := e.h.count(`SELECT count(*) FROM messages WHERE type NOT IN ('mls_application','mls_commit')`); got != 0 {
		t.Fatalf("%d message rows are not MLS envelopes", got)
	}
	// No private key material is stored server-side.
	var payloadText string
	if err := e.h.pool.QueryRow(ctx, `SELECT payload::text FROM messages ORDER BY created_at LIMIT 1`).Scan(&payloadText); err != nil {
		t.Fatalf("payload: %v", err)
	}
	if strings.Contains(payloadText, "private") || strings.Contains(payloadText, "welcome_hex") {
		t.Fatalf("unexpected key material in stored payload: %s", payloadText)
	}
	// Client state files are encrypted at rest: no identity, key or plaintext.
	for _, n := range e.nodes {
		raw, err := os.ReadFile(n.state)
		if err != nil {
			t.Fatalf("read state %s: %v", n.state, err)
		}
		for _, secret := range append([]string{n.identity}, markers...) {
			if bytes.Contains(raw, []byte(secret)) {
				t.Fatalf("state file %s leaks %q", n.state, secret)
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Test 2: duplicate commit / replay behavior
// ---------------------------------------------------------------------------

// TestE2E_MLS_DuplicateCommit proves the client-side half of the delivery
// guarantees: the server accepts MLS envelopes opaquely, so a replayed commit or
// application message reaches the client twice; MLS must reject the second copy
// without advancing the epoch or corrupting the group, and normal traffic must
// continue afterwards.
func TestE2E_MLS_DuplicateCommit(t *testing.T) {
	e := newMLSE2E(t)
	a1, b1, wsB := e.twoParty()

	// A1 adds a third device C; this commit is the one we will deliver twice.
	c := e.newStateNode("device-c")
	kpC := e.keyPackage(c)
	addC := e.addMember(a1, kpC)
	if addC.Epoch != 2 {
		t.Fatalf("add C epoch = %d, want 2", addC.Epoch)
	}
	e.postCommit(a1, addC.CommitHex, "e2e-add-c")
	e.dispatchAll(b1)
	evCommit := e.nextMLSEvent(wsB, b1)
	res, out, err := e.process(b1, evCommit)
	if err != nil || res.Kind != "commit" || res.Epoch != addC.Epoch {
		t.Fatalf("B1 apply commit: %v kind=%s epoch=%d (%s)", err, res.Kind, res.Epoch, out)
	}
	e.ack(wsB, b1, evCommit.Seq)

	// The exact same commit bytes posted again as a new message: the server
	// cannot tell (it only sees opaque hex) and stores a second row.
	e.postCommit(a1, addC.CommitHex, "e2e-duplicate-commit")
	if n := e.h.count(`SELECT count(*) FROM messages WHERE payload->>'commit_hex' = $1`, addC.CommitHex); n != 2 {
		t.Fatalf("stored copies of the replayed commit = %d, want 2 (server is epoch-blind by design)", n)
	}
	out = e.expectRejected(wsB, b1, "duplicate commit")

	// The rejected replay must not have advanced the epoch: epoch-2 traffic
	// still decrypts and the roster is unchanged.
	if got := len(e.members(b1)); got != 3 {
		t.Fatalf("B1 roster after duplicate commit = %d, want 3", got)
	}
	marker := "e2e-after-duplicate-commit"
	resApp, ctApp := e.sendApplication(a1, marker, "e2e-dup-app-1")
	e.deliverApplication(wsB, b1, marker)

	// A replayed application ciphertext (new client_msg_id, same MLS bytes) is
	// a new server row but must be rejected by MLS replay protection.
	e.postExpect(a1, http.StatusCreated, "mls_application", map[string]any{"ciphertext_hex": ctApp}, "e2e-replay-app")
	out = e.expectRejected(wsB, b1, "replayed application ciphertext")

	// State is intact after both rejections.
	marker2 := "e2e-after-replay"
	e.sendApplication(a1, marker2, "e2e-dup-app-2")
	e.deliverApplication(wsB, b1, marker2)
	_ = resApp
	t.Logf("duplicate commit and application replay were both rejected")
}

// ---------------------------------------------------------------------------
// Test 3: conflicting commits
// ---------------------------------------------------------------------------

// TestE2E_MLS_ConflictingCommits proves that two commits created from the same
// epoch cannot be silently merged. The server (by design, it cannot read MLS)
// accepts both; each client rejects the other's commit because its own commit
// already advanced the epoch. The result is an explicitly forked group: neither
// side can decrypt the other's later ciphertext. Product recovery requires
// serializing commits server-side or re-adding the diverged device.
func TestE2E_MLS_ConflictingCommits(t *testing.T) {
	e := newMLSE2E(t)
	a1, b1, wsB := e.twoParty()
	wsA := e.dial(a1)

	// Both devices are at epoch 1. Each creates a different commit from that
	// base epoch and merges it locally, so both are at epoch 2 afterwards.
	leafB1 := e.leafOf(a1, "device-b1")
	leafA1 := e.leafOf(b1, "device-a1")
	commitA := e.removeMember(a1, leafB1) // A1 removes B1
	commitB := e.removeMember(b1, leafA1) // B1 removes A1
	e.postCommit(a1, commitA, "e2e-conflict-a")
	e.postCommit(b1, commitB, "e2e-conflict-b")

	// Each side receives the other commit (created at the old epoch).
	e.dispatchAll(a1)
	outA := e.expectRejected(wsA, a1, "conflicting commit from B1")
	e.dispatchAll(b1)
	outB := e.expectRejected(wsB, b1, "conflicting commit from A1")
	if !strings.Contains(outA, "decryption failed") || !strings.Contains(outB, "decryption failed") {
		t.Fatalf("unexpected conflict errors: A1=%q B1=%q", outA, outB)
	}

	// Each side really did merge only its own commit: the rosters diverged.
	if got := e.members(a1); len(got) != 1 || string(got[0].Identity) != "device-a1" {
		t.Fatalf("A1 roster after conflict = %d members (want only device-a1)", len(got))
	}
	if got := e.members(b1); len(got) != 1 || string(got[0].Identity) != "device-b1" {
		t.Fatalf("B1 roster after conflict = %d members (want only device-b1)", len(got))
	}

	// The fork is detectable from the ciphertext too: A1's epoch-2 message does
	// not decrypt on B1's epoch-2 branch.
	marker := "e2e-diverged"
	e.sendApplication(a1, marker, "e2e-conflict-app")
	e.dispatchAll(b1)
	out := e.expectRejected(wsB, b1, "cross-branch ciphertext")
	if !strings.Contains(out, "decryption failed") {
		t.Fatalf("unexpected divergence error: %q", out)
	}
	t.Logf("conflicting commits rejected on both sides; forked group detected (no silent merge)")
}

// ---------------------------------------------------------------------------
// Test 4: socket ACKs produce delivery receipts (regression test)
// ---------------------------------------------------------------------------

// TestE2E_MLS_WSACKDeliveryReceipt exercises the ACK path a real client uses:
// the device acknowledges on the WebSocket. The ACK transaction must move the
// per-chat marker and queue chat.delivered for the sender's other devices in the
// same transaction (store.go AckWithReceipts). This was a real POC server bug:
// api.go handleWS called plain engine.Ack, so socket ACKs moved the cursor but
// never told the sender. The bug is fixed (handleWS now calls AckWithReceipts);
// this test guards the contract and failed before the fix.
func TestE2E_MLS_WSACKDeliveryReceipt(t *testing.T) {
	e := newMLSE2E(t)
	a1, b1, wsB := e.twoParty()
	wsA := e.dial(a1)

	marker := "e2e-ws-ack-receipt"
	res, _ := e.sendApplication(a1, marker, "e2e-ws-ack-receipt-1")
	e.deliverApplication(wsB, b1, marker) // decrypts and ACKs over the real WebSocket
	if got := e.h.ackedSeq(b1.dev.DeviceID); got < 1 {
		t.Fatalf("WS ACK did not move the durable cursor: %d", got)
	}

	// Contract: the ACK transaction records the receipt and notifies the sender.
	deadline := time.Now().Add(3 * time.Second)
	var stateRows, receiptRows int
	for time.Now().Before(deadline) {
		stateRows = e.h.count(`SELECT count(*) FROM delivery_state WHERE chat_id=$1 AND user_id=$2 AND delivered_seq >= $3`,
			e.chatID, e.bob, res.ChatSeq)
		receiptRows = e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, a1.dev.DeviceID)
		if stateRows > 0 && receiptRows > 0 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if stateRows == 0 || receiptRows == 0 {
		t.Fatalf("REGRESSION: ACK over the POC WebSocket moved the device cursor but produced no delivery receipt "+
			"(delivery_state rows=%d, sender chat.delivered rows=%d). "+
			"A socket ACK must run Engine.AckWithReceipts (internal/poc/delivery/api.go handleWS), so delivery_state and "+
			"chat.delivered are written in the ACK transaction. Expected: delivery_state delivered_seq>=%d and one "+
			"chat.delivered event for device %s.", stateRows, receiptRows, res.ChatSeq, a1.dev.DeviceID)
	}
	// The sender must be told exactly once, as a real WebSocket frame.
	e.dispatchAll(a1)
	ev := e.nextEvent(wsA, 5*time.Second)
	if ev.Type != "chat.delivered" {
		t.Fatalf("sender event type = %q, want chat.delivered", ev.Type)
	}
	var receipt receiptPayload
	if err := json.Unmarshal(ev.Payload, &receipt); err != nil {
		t.Fatalf("receipt payload: %v (%s)", err, ev.Payload)
	}
	if receipt.ChatID != e.chatID || receipt.UserID != e.bob || receipt.Seq != res.ChatSeq {
		t.Fatalf("receipt payload = %+v, want chat %s user %s seq %d", receipt, e.chatID, e.bob, res.ChatSeq)
	}
	e.ack(wsA, a1, ev.Seq)
	// The acking device itself never gets a receipt for its own ACK.
	if n := e.h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, b1.dev.DeviceID); n != 0 {
		t.Fatalf("acking device received %d self-receipts, want 0", n)
	}
}

// ---------------------------------------------------------------------------
// Test 5: the real cmd/poc-delivery binary as a child process
// ---------------------------------------------------------------------------

// TestE2E_RealPocServerProcess runs the full server process (cmd/poc-delivery),
// not just the package: real process start, real process restart, real HTTP and
// WebSocket on loopback, and the Rust clients as independent processes. It
// requires NEXUS_E2E_SERVER_BIN (built by scripts/e2e-mls.ps1).
func TestE2E_RealPocServerProcess(t *testing.T) {
	bin := os.Getenv("NEXUS_E2E_SERVER_BIN")
	if bin == "" {
		t.Skip("NEXUS_E2E_SERVER_BIN is not set; build with: go build -o bin/poc-delivery ./cmd/poc-delivery")
	}
	cli := e2eCLI(t)
	dsn := os.Getenv("NEXUS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("NEXUS_TEST_DATABASE_URL is not set; needs an exclusive migrated database")
	}

	ctx := context.Background()
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatalf("pool: %v", err)
	}
	t.Cleanup(pool.Close)
	if err := pool.Ping(ctx); err != nil {
		t.Fatalf("ping: %v", err)
	}
	if _, err := pool.Exec(ctx, `TRUNCATE device_outbox, messages, chat_members, chats, devices, sessions, refresh_tokens, users CASCADE`); err != nil {
		t.Fatalf("truncate: %v", err)
	}
	store := NewStore(pool)
	alice, err := store.CreateUser(ctx, "Alice")
	if err != nil {
		t.Fatalf("user: %v", err)
	}
	bob, err := store.CreateUser(ctx, "Bob")
	if err != nil {
		t.Fatalf("user: %v", err)
	}
	a1dev, err := NewDevice(ctx, store, []byte(e2eSecret), alice, "ios", "A1")
	if err != nil {
		t.Fatalf("device: %v", err)
	}
	b1dev, err := NewDevice(ctx, store, []byte(e2eSecret), bob, "android", "B1")
	if err != nil {
		t.Fatalf("device: %v", err)
	}
	chatID, err := store.CreateDirectChat(ctx, alice, bob)
	if err != nil {
		t.Fatalf("chat: %v", err)
	}
	gidHex := hex.EncodeToString([]byte(chatID))

	dir := t.TempDir()
	a1 := &mlsNode{identity: "device-a1", state: filepath.Join(dir, "a1.state"), keyHex: strings.Repeat("11", 32), dev: a1dev}
	b1 := &mlsNode{identity: "device-b1", state: filepath.Join(dir, "b1.state"), keyHex: strings.Repeat("22", 32), dev: b1dev}
	runCLI(t, cli, "create", a1.identity, a1.state, a1.keyHex)
	runCLI(t, cli, "create", b1.identity, b1.state, b1.keyHex)

	srv := startPocServerProc(t, bin, dsn)
	if epoch := rustCreateGroup(t, cli, a1, gidHex); epoch != 0 {
		t.Fatalf("create-group epoch = %d, want 0", epoch)
	}
	kpB := rustKeyPackage(t, cli, b1)
	addB := rustAddMember(t, cli, a1, gidHex, kpB)
	if addB.Epoch != 1 {
		t.Fatalf("add epoch = %d, want 1", addB.Epoch)
	}
	if got := rustJoin(t, cli, b1, gidHex, addB.WelcomeHex); got != addB.Epoch {
		t.Fatalf("join epoch = %d, want %d", got, addB.Epoch)
	}

	// Message 1 through the real binary.
	wsB := dialWS(t, srv.baseURL(), b1.dev.Token, b1.dev.DeviceID, 0)
	marker1 := "real-server-secret-1"
	ct1 := rustEncrypt(t, cli, a1, gidHex, marker1)
	status, res1, raw := postMessageRequest(t, srv.baseURL(), a1.dev.Token, a1.dev.DeviceID, chatID, "mls_application",
		map[string]any{"ciphertext_hex": ct1}, "real-msg-1")
	if status != http.StatusCreated {
		t.Fatalf("post status = %d: %s", status, raw)
	}
	ev1 := realNextEvent(t, wsB)
	processed, out, err := rustProcess(t, cli, b1, gidHex, eventMLSBytes(t, ev1))
	if err != nil || processed.Kind != "application" || string(mustHex(t, processed.PlaintextHex)) != marker1 {
		t.Fatalf("real server message not decrypted: %v kind=%s out=%s", err, processed.Kind, out)
	}
	wsB.ack(ev1.Seq)
	waitAcked(t, pool, b1.dev.DeviceID, ev1.Seq)

	// Idempotent resend against the real server.
	before := countRows(t, pool, `SELECT count(*) FROM messages`)
	status, dup, raw := postMessageRequest(t, srv.baseURL(), a1.dev.Token, a1.dev.DeviceID, chatID, "mls_application",
		map[string]any{"ciphertext_hex": ct1}, "real-msg-1")
	if status != http.StatusOK || !dup.Duplicate || dup.MessageID != res1.MessageID {
		t.Fatalf("resend status=%d duplicate=%v msg=%s: %s", status, dup.Duplicate, dup.MessageID, raw)
	}
	if got := countRows(t, pool, `SELECT count(*) FROM messages`); got != before {
		t.Fatalf("resend created a second row: %d -> %d", before, got)
	}
	if got := countRows(t, pool, `SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='message.new'`, b1.dev.DeviceID); got != 1 {
		t.Fatalf("B1 message.new events = %d, want 1", got)
	}

	// Real server process restart: OS process dies, durable state survives.
	oldPID := srv.pid()
	ackedBefore := ackedSeqOf(t, pool, b1.dev.DeviceID)
	srv.restart()
	if newPID := srv.pid(); newPID == oldPID {
		t.Fatalf("server was not actually restarted: pid %d", oldPID)
	}
	wsB = dialWS(t, srv.baseURL(), b1.dev.Token, b1.dev.DeviceID, ackedBefore)
	marker2 := "real-server-secret-2"
	ct2 := rustEncrypt(t, cli, a1, gidHex, marker2)
	if status, _, raw := postMessageRequest(t, srv.baseURL(), a1.dev.Token, a1.dev.DeviceID, chatID, "mls_application",
		map[string]any{"ciphertext_hex": ct2}, "real-msg-2"); status != http.StatusCreated {
		t.Fatalf("post after restart = %d: %s", status, raw)
	}
	ev2 := realNextEvent(t, wsB)
	processed, out, err = rustProcess(t, cli, b1, gidHex, eventMLSBytes(t, ev2))
	if err != nil || processed.Kind != "application" || string(mustHex(t, processed.PlaintextHex)) != marker2 {
		t.Fatalf("message after real server restart not decrypted: %v kind=%s out=%s", err, processed.Kind, out)
	}
	wsB.ack(ev2.Seq)
	waitAcked(t, pool, b1.dev.DeviceID, ev2.Seq)

	// Offline recovery through REST /sync, then reconnect the socket.
	wsB.close()
	marker3 := "real-server-secret-3"
	ct3 := rustEncrypt(t, cli, a1, gidHex, marker3)
	if status, _, raw := postMessageRequest(t, srv.baseURL(), a1.dev.Token, a1.dev.DeviceID, chatID, "mls_application",
		map[string]any{"ciphertext_hex": ct3}, "real-msg-3"); status != http.StatusCreated {
		t.Fatalf("post while offline = %d: %s", status, raw)
	}
	cursor := ackedSeqOf(t, pool, b1.dev.DeviceID)
	events, _ := fetchSync(t, srv.baseURL(), b1.dev.Token, b1.dev.DeviceID, cursor)
	if len(events) != 1 {
		t.Fatalf("REST sync returned %d events, want 1", len(events))
	}
	if ct, _ := eventMLSHex(t, events[0]); ct != ct3 {
		t.Fatalf("synced ciphertext differs from the sent one")
	}
	processed, out, err = rustProcess(t, cli, b1, gidHex, eventMLSBytes(t, events[0]))
	if err != nil || processed.Kind != "application" || string(mustHex(t, processed.PlaintextHex)) != marker3 {
		t.Fatalf("offline message not decrypted after sync: %v kind=%s out=%s", err, processed.Kind, out)
	}
	// Reconnect and ACK the recovered event over the socket (the only ACK
	// transport the POC exposes).
	wsB = dialWS(t, srv.baseURL(), b1.dev.Token, b1.dev.DeviceID, cursor)
	ev3 := realNextEvent(t, wsB)
	if ev3.Seq != events[0].Seq {
		t.Fatalf("replayed seq = %d, want %d (ordering)", ev3.Seq, events[0].Seq)
	}
	wsB.ack(ev3.Seq)
	waitAcked(t, pool, b1.dev.DeviceID, ev3.Seq)
	if tail, _ := fetchSync(t, srv.baseURL(), b1.dev.Token, b1.dev.DeviceID, ev3.Seq); len(tail) != 0 {
		t.Fatalf("sync after recovery replayed %d duplicates", len(tail))
	}

	// Server logs and storage never contain MLS plaintext.
	for _, marker := range []string{marker1, marker2, marker3} {
		if strings.Contains(srv.logs.String(), marker) {
			t.Fatalf("plaintext %q found in the real server's logs", marker)
		}
		var n int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM messages WHERE payload::text LIKE '%' || $1 || '%'`, marker).Scan(&n); err != nil {
			t.Fatalf("db check: %v", err)
		}
		if n != 0 {
			t.Fatalf("plaintext %q found in PostgreSQL", marker)
		}
	}
	if !strings.Contains(srv.logs.String(), "poc-delivery listening") {
		t.Logf("server startup log not captured; logs: %s", srv.logs.String())
	}
	resp, err := http.Get(srv.baseURL() + "/poc/v1/healthz")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("real server unhealthy after restart: %v %v", err, resp)
	}
	_ = resp.Body.Close()
}

// ---------------------------------------------------------------------------
// CLI process runner
// ---------------------------------------------------------------------------

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatalf("hex: %v", err)
	}
	return b
}

// runCLI runs one nexus-crypto-cli operation and fails the test on error.
func runCLI(t *testing.T, cli string, args ...string) string {
	t.Helper()
	out, err := exec.Command(cli, args...).CombinedOutput()
	if err != nil {
		t.Fatalf("cli %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

// runCLIError runs a CLI operation that is expected to fail (validation tests).
func runCLIError(t *testing.T, cli string, args ...string) (string, error) {
	t.Helper()
	out, err := exec.Command(cli, args...).CombinedOutput()
	return strings.TrimSpace(string(out)), err
}

func cliTempFile(t *testing.T, dir, tag string) string {
	t.Helper()
	return filepath.Join(dir, fmt.Sprintf("%s.%d", tag, e2eFileSeq.Add(1)))
}

func rustKeyPackage(t *testing.T, cli string, n *mlsNode) string {
	t.Helper()
	out := cliTempFile(t, filepath.Dir(n.state), n.identity+".kp")
	runCLI(t, cli, "keypackage", n.identity, n.state, n.keyHex, out)
	fi, err := os.Stat(out)
	if err != nil || fi.Size() == 0 {
		t.Fatalf("keypackage %s: %v", out, err)
	}
	return out
}

func rustCreateGroup(t *testing.T, cli string, n *mlsNode, gidHex string) uint64 {
	t.Helper()
	out := runCLI(t, cli, "create-group", n.identity, n.state, n.keyHex, gidHex)
	epoch, err := strconv.ParseUint(out, 10, 64)
	if err != nil {
		t.Fatalf("create-group output %q: %v", out, err)
	}
	return epoch
}

func rustAddMember(t *testing.T, cli string, n *mlsNode, gidHex, kpPath string) cliAddResult {
	t.Helper()
	out := runCLI(t, cli, "add-member", n.identity, n.state, n.keyHex, gidHex, kpPath)
	var res cliAddResult
	if err := json.Unmarshal([]byte(out), &res); err != nil {
		t.Fatalf("add-member json: %v (%s)", err, out)
	}
	return res
}

func rustJoin(t *testing.T, cli string, n *mlsNode, gidHex, welcomeHex string) uint64 {
	t.Helper()
	welcome := cliTempFile(t, filepath.Dir(n.state), n.identity+".welcome")
	if err := os.WriteFile(welcome, mustHex(t, welcomeHex), 0o600); err != nil {
		t.Fatal(err)
	}
	out := runCLI(t, cli, "join", n.identity, n.state, n.keyHex, gidHex, welcome)
	epoch, err := strconv.ParseUint(out, 10, 64)
	if err != nil {
		t.Fatalf("join output %q: %v", out, err)
	}
	return epoch
}

func rustEncrypt(t *testing.T, cli string, n *mlsNode, gidHex, plaintext string) string {
	t.Helper()
	pt := cliTempFile(t, filepath.Dir(n.state), n.identity+".pt")
	ct := pt + ".ct"
	if err := os.WriteFile(pt, []byte(plaintext), 0o600); err != nil {
		t.Fatal(err)
	}
	runCLI(t, cli, "encrypt", n.identity, n.state, n.keyHex, gidHex, pt, ct)
	raw, err := os.ReadFile(ct)
	if err != nil || len(raw) == 0 {
		t.Fatalf("ciphertext %s: %v", ct, err)
	}
	return hex.EncodeToString(raw)
}

func rustProcess(t *testing.T, cli string, n *mlsNode, gidHex string, message []byte) (cliProcessed, string, error) {
	t.Helper()
	path := cliTempFile(t, filepath.Dir(n.state), n.identity+".msg")
	if err := os.WriteFile(path, message, 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(cli, "process", n.identity, n.state, n.keyHex, gidHex, path).CombinedOutput()
	text := strings.TrimSpace(string(out))
	var res cliProcessed
	if err == nil {
		if jerr := json.Unmarshal([]byte(text), &res); jerr != nil {
			t.Fatalf("process json: %v (%s)", jerr, text)
		}
	}
	return res, text, err
}

func rustMembers(t *testing.T, cli string, n *mlsNode, gidHex string) []cliMember {
	t.Helper()
	out := runCLI(t, cli, "members", n.identity, n.state, n.keyHex, gidHex)
	var members []cliMember
	if err := json.Unmarshal([]byte(out), &members); err != nil {
		t.Fatalf("members json: %v (%s)", err, out)
	}
	return members
}

func rustRemoveMember(t *testing.T, cli string, n *mlsNode, gidHex string, leaf uint32) string {
	t.Helper()
	return runCLI(t, cli, "remove-member", n.identity, n.state, n.keyHex, gidHex, fmt.Sprint(leaf))
}

// ---------------------------------------------------------------------------
// HTTP / WebSocket helpers (shared with tests and the real-server test)
// ---------------------------------------------------------------------------

// eventMLSHex extracts the MLS bytes carried by a message.new event.
func eventMLSHex(t *testing.T, ev Envelope) (ciphertext, commit string) {
	t.Helper()
	var wrap struct {
		Payload struct {
			CiphertextHex string `json:"ciphertext_hex"`
			CommitHex     string `json:"commit_hex"`
		} `json:"payload"`
	}
	if err := json.Unmarshal(ev.Payload, &wrap); err != nil {
		t.Fatalf("event payload: %v (%s)", err, ev.Payload)
	}
	return wrap.Payload.CiphertextHex, wrap.Payload.CommitHex
}

func eventMLSBytes(t *testing.T, ev Envelope) []byte {
	t.Helper()
	ct, commit := eventMLSHex(t, ev)
	raw := ct
	if raw == "" {
		raw = commit
	}
	if raw == "" {
		t.Fatalf("event has neither ciphertext_hex nor commit_hex: %s", ev.Payload)
	}
	return mustHex(t, raw)
}

// postMessageRequest stores one MLS envelope through the HTTP API. It returns
// the raw body too so callers can report unexpected statuses verbatim.
func postMessageRequest(t *testing.T, baseURL, token, deviceID, chatID, kind string, payload map[string]any, clientMsgID string) (int, SendResult, string) {
	t.Helper()
	body, err := json.Marshal(map[string]any{
		"client_msg_id": uuid.NewSHA1(uuid.NameSpaceOID, []byte(clientMsgID)).String(),
		"type":          kind,
		"payload":       payload,
	})
	if err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest(http.MethodPost, baseURL+"/poc/v1/chats/"+chatID+"/messages", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Device-Id", deviceID)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("post: %v", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	var res SendResult
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &res)
	}
	return resp.StatusCode, res, string(raw)
}

// fetchSync implements GET /poc/v1/sync?since_seq=N.
func fetchSync(t *testing.T, baseURL, token, deviceID string, since int64) ([]Envelope, int64) {
	t.Helper()
	req, err := http.NewRequest(http.MethodGet, fmt.Sprintf("%s/poc/v1/sync?since_seq=%d", baseURL, since), nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Device-Id", deviceID)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("sync: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		raw, _ := io.ReadAll(resp.Body)
		t.Fatalf("sync status %d: %s", resp.StatusCode, raw)
	}
	var out struct {
		Events []Envelope `json:"events"`
		Head   int64      `json:"head_seq"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatalf("decode sync: %v", err)
	}
	return out.Events, out.Head
}

// dialWS connects to the POC WebSocket at a durable cursor (real loopback
// WebSocket; the server replays everything after since_seq before going live).
func dialWS(t *testing.T, baseURL, token, deviceID string, since int64) *wsClient {
	t.Helper()
	wsURL := "ws" + strings.TrimPrefix(baseURL, "http") + fmt.Sprintf("/poc/v1/ws?token=%s&since_seq=%d", url.QueryEscape(token), since)
	conn, _, err := websocket.Dial(context.Background(), wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{"X-Device-Id": []string{deviceID}},
	})
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	c := &wsClient{t: t, conn: conn}
	t.Cleanup(func() { _ = conn.CloseNow() })
	return c
}

// ---------------------------------------------------------------------------
// Real server process helpers
// ---------------------------------------------------------------------------

type syncLog struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *syncLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *syncLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// pocServerProc owns one real cmd/poc-delivery child process.
type pocServerProc struct {
	t    *testing.T
	bin  string
	dsn  string
	addr string
	logs *syncLog
	cmd  *exec.Cmd
}

func startPocServerProc(t *testing.T, bin, dsn string) *pocServerProc {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("free port: %v", err)
	}
	port := l.Addr().(*net.TCPAddr).Port
	_ = l.Close()
	s := &pocServerProc{t: t, bin: bin, dsn: dsn, addr: fmt.Sprintf("127.0.0.1:%d", port), logs: &syncLog{}}
	s.start()
	t.Cleanup(s.stop)
	return s
}

func (s *pocServerProc) baseURL() string { return "http://" + s.addr }

func (s *pocServerProc) pid() int {
	if s.cmd == nil || s.cmd.Process == nil {
		return 0
	}
	return s.cmd.Process.Pid
}

func (s *pocServerProc) start() {
	s.t.Helper()
	cmd := exec.Command(s.bin,
		"-addr", s.addr,
		"-dsn", s.dsn,
		"-secret", e2eSecret,
		"-dispatch-ms", "5",
	)
	cmd.Stdout = s.logs
	cmd.Stderr = s.logs
	if err := cmd.Start(); err != nil {
		s.t.Fatalf("start poc-delivery: %v", err)
	}
	s.cmd = cmd
	s.waitHealthy()
}

func (s *pocServerProc) waitHealthy() {
	s.t.Helper()
	client := &http.Client{Timeout: 500 * time.Millisecond}
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		resp, err := client.Get(s.baseURL() + "/poc/v1/healthz")
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				return
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	s.t.Fatalf("poc-delivery did not become healthy at %s; logs:\n%s", s.baseURL(), s.logs.String())
}

func (s *pocServerProc) stop() {
	if s.cmd == nil {
		return
	}
	_ = s.cmd.Process.Kill()
	done := make(chan struct{})
	go func() {
		_ = s.cmd.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		s.t.Log("poc-delivery process did not exit in time")
	}
	s.cmd = nil
}

func (s *pocServerProc) restart() {
	s.t.Helper()
	s.stop()
	s.start()
}

// realNextEvent waits for the next MLS envelope from the real server, skipping
// and ACKing delivery-receipt frames (the real server now fans them out too).
func realNextEvent(t *testing.T, ws *wsClient) Envelope {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			t.Fatal("real server delivered no MLS envelope")
		}
		ev, ok := ws.next(remaining)
		if !ok {
			t.Fatal("real server delivered no event")
		}
		if ev.Type == "message.new" {
			return ev
		}
		ws.ack(ev.Seq)
	}
}

func waitAcked(t *testing.T, pool *pgxpool.Pool, deviceID string, want int64) {
	t.Helper()
	waitFor(t, 5*time.Second, fmt.Sprintf("ACK persisted for %s seq=%d", deviceID, want), func() bool {
		return ackedSeqOf(t, pool, deviceID) >= want
	})
}

func ackedSeqOf(t *testing.T, pool *pgxpool.Pool, deviceID string) int64 {
	t.Helper()
	var seq int64
	if err := pool.QueryRow(context.Background(), `SELECT last_acked_seq FROM devices WHERE id=$1`, deviceID).Scan(&seq); err != nil {
		t.Fatalf("acked seq: %v", err)
	}
	return seq
}

func countRows(t *testing.T, pool *pgxpool.Pool, query string, args ...any) int {
	t.Helper()
	var n int
	if err := pool.QueryRow(context.Background(), query, args...).Scan(&n); err != nil {
		t.Fatalf("count: %v", err)
	}
	return n
}

// ---------------------------------------------------------------------------
// In-process server helpers (kept from the original harness)
// ---------------------------------------------------------------------------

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

// restartServer models a server process restart: the HTTP listener, Hub and
// Engine are recreated over the same PostgreSQL, so all delivery state (outbox,
// cursors) has to survive in the database.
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
