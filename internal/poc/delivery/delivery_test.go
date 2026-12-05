package delivery

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

// ---------------------------------------------------------------------------
// harness
// ---------------------------------------------------------------------------

type harness struct {
	t      *testing.T
	pool   *pgxpool.Pool
	store  *Store
	engine *Engine
	hub    *Hub
	api    *API
	srv    *httptest.Server
	secret []byte
	logBuf *bytes.Buffer
}

func testDSN(t *testing.T) string {
	t.Helper()
	dsn := os.Getenv("NEXUS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("NEXUS_TEST_DATABASE_URL is not set; skipping PostgreSQL integration test")
	}
	return dsn
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	ctx := context.Background()
	poolCfg, err := pgxpool.ParseConfig(testDSN(t))
	if err != nil {
		t.Fatalf("parse dsn: %v", err)
	}
	poolCfg.MaxConns = 30
	pool, err := pgxpool.NewWithConfig(ctx, poolCfg)
	if err != nil {
		t.Fatalf("pool: %v", err)
	}
	if err := pool.Ping(ctx); err != nil {
		t.Fatalf("ping: %v", err)
	}
	_, err = pool.Exec(ctx, `TRUNCATE device_outbox, messages, chat_members, chats, devices, sessions, refresh_tokens, users CASCADE`)
	if err != nil {
		t.Fatalf("truncate: %v", err)
	}

	logBuf := &bytes.Buffer{}
	log := slog.New(slog.NewTextHandler(io.MultiWriter(os.Stderr, logBuf), &slog.HandlerOptions{Level: slog.LevelWarn}))
	store := NewStore(pool)
	engine := NewEngine(store, log)
	hub := NewHub(log)
	secret := []byte("test-secret")
	api := NewAPI(engine, hub, secret, true, log)
	srv := httptest.NewServer(api.Handler())

	h := &harness{t: t, pool: pool, store: store, engine: engine, hub: hub, api: api, srv: srv, secret: secret, logBuf: logBuf}
	t.Cleanup(func() {
		srv.Close()
		pool.Close()
	})
	return h
}

func (h *harness) seedChat() (a, b SeedEnv, chatID string) {
	h.t.Helper()
	a, b, chatID, err := SeedChat(context.Background(), h.store, h.secret)
	if err != nil {
		h.t.Fatalf("seed: %v", err)
	}
	return a, b, chatID
}

func (h *harness) trySend(token, deviceID, chatID, clientMsgID, text string) (int, SendResult, error) {
	// The database column is uuid; map human-readable test keys deterministically.
	msgID := uuid.NewSHA1(uuid.NameSpaceOID, []byte(clientMsgID)).String()
	body := fmt.Sprintf(`{"client_msg_id":%q,"type":"text","payload":{"text":%q}}`, msgID, text)
	req, _ := http.NewRequest(http.MethodPost, h.srv.URL+"/poc/v1/chats/"+chatID+"/messages", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Device-Id", deviceID)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, SendResult{}, err
	}
	defer resp.Body.Close()
	var res SendResult
	if resp.StatusCode == http.StatusCreated || resp.StatusCode == http.StatusOK {
		if err := json.NewDecoder(resp.Body).Decode(&res); err != nil {
			return resp.StatusCode, res, err
		}
	}
	return resp.StatusCode, res, nil
}

func (h *harness) send(token, deviceID, chatID, clientMsgID, text string) (int, SendResult) {
	h.t.Helper()
	status, res, err := h.trySend(token, deviceID, chatID, clientMsgID, text)
	if err != nil {
		h.t.Fatalf("send: %v", err)
	}
	return status, res
}

func (h *harness) sync(token, deviceID string, since int64) []Envelope {
	h.t.Helper()
	req, _ := http.NewRequest(http.MethodGet, fmt.Sprintf("%s/poc/v1/sync?since_seq=%d", h.srv.URL, since), nil)
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Device-Id", deviceID)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		h.t.Fatalf("sync: %v", err)
	}
	defer resp.Body.Close()
	var out struct {
		Events []Envelope `json:"events"`
		Head   int64      `json:"head_seq"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		h.t.Fatalf("decode sync: %v", err)
	}
	return out.Events
}

func (h *harness) count(query string, args ...any) int {
	h.t.Helper()
	var n int
	if err := h.pool.QueryRow(context.Background(), query, args...).Scan(&n); err != nil {
		h.t.Fatalf("count: %v", err)
	}
	return n
}

// ---------------------------------------------------------------------------
// websocket client
// ---------------------------------------------------------------------------

type wsClient struct {
	t    *testing.T
	conn *websocket.Conn
}

func (h *harness) dial(token, deviceID string, since int64) *wsClient {
	h.t.Helper()
	url := fmt.Sprintf("%s/poc/v1/ws?token=%s&since_seq=%d",
		"ws"+strings.TrimPrefix(h.srv.URL, "http"), token, since)
	conn, _, err := websocket.Dial(context.Background(), url, &websocket.DialOptions{
		HTTPHeader: http.Header{"X-Device-Id": []string{deviceID}},
	})
	if err != nil {
		h.t.Fatalf("ws dial: %v", err)
	}
	c := &wsClient{t: h.t, conn: conn}
	h.t.Cleanup(func() { _ = conn.CloseNow() })
	waitFor(h.t, 2*time.Second, "ws registration", func() bool { return h.hub.Online(deviceID) })
	return c
}

// next returns the next event frame, skipping ready frames.
func (c *wsClient) next(timeout time.Duration) (Envelope, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	for {
		_, data, err := c.conn.Read(ctx)
		if err != nil {
			return Envelope{}, false
		}
		var frame struct {
			Type  string    `json:"type"`
			Event *Envelope `json:"event"`
		}
		if err := json.Unmarshal(data, &frame); err != nil {
			continue
		}
		if frame.Type == "event" && frame.Event != nil {
			return *frame.Event, true
		}
	}
}

func (c *wsClient) ack(seq int64) {
	c.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	payload := fmt.Sprintf(`{"type":"ack","seq":%d}`, seq)
	if err := c.conn.Write(ctx, websocket.MessageText, []byte(payload)); err != nil {
		c.t.Fatalf("ws ack: %v", err)
	}
}

func (c *wsClient) close() { _ = c.conn.Close(websocket.StatusNormalClosure, "bye") }

func waitFor(t *testing.T, timeout time.Duration, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timeout waiting for %s", what)
}

// drain runs the dispatcher until every event for the device is delivered.
func (h *harness) drain(d *Dispatcher, deviceID string) {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := d.DispatchOnce(context.Background()); err != nil {
			h.t.Fatalf("dispatch: %v", err)
		}
		if h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND delivered_at IS NULL`, deviceID) == 0 {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	h.t.Fatalf("outbox for %s was not drained", deviceID)
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

func TestNormalDeliveryAndAck(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	ws := h.dial(bob.Token, bob.DeviceID, 0)

	status, sent := h.send(alice.Token, alice.DeviceID, chatID, "cmid-1", "hello")
	if status != http.StatusCreated {
		t.Fatalf("send status = %d", status)
	}
	if sent.ChatSeq != 1 {
		t.Fatalf("chat_seq = %d, want 1", sent.ChatSeq)
	}

	d := NewDispatcher(h.store, h.hub, slog.Default())
	h.drain(d, bob.DeviceID)

	ev, ok := ws.next(3 * time.Second)
	if !ok {
		t.Fatal("no event received")
	}
	if ev.Seq != 1 || ev.Type != "message.new" {
		t.Fatalf("event = %+v", ev)
	}
	var payload MessagePayload
	if err := json.Unmarshal(ev.Payload, &payload); err != nil {
		t.Fatalf("payload: %v", err)
	}
	if payload.MessageID != sent.MessageID || payload.ChatSeq != 1 {
		t.Fatalf("payload = %+v", payload)
	}

	ws.ack(1)
	waitFor(t, 3*time.Second, "ack persisted", func() bool {
		return h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND acked_at IS NOT NULL`, bob.DeviceID) == 1
	})
	if got := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND delivered_at IS NOT NULL AND acked_at IS NOT NULL`, bob.DeviceID); got != 1 {
		t.Fatalf("acked+delivered rows = %d", got)
	}
}

func TestIdempotentReplayDoesNotDuplicate(t *testing.T) {
	h := newHarness(t)
	alice, _, chatID := h.seedChat()

	status1, first := h.send(alice.Token, alice.DeviceID, chatID, "same-key", "one")
	status2, second := h.send(alice.Token, alice.DeviceID, chatID, "same-key", "one")

	if status1 != http.StatusCreated || status2 != http.StatusOK {
		t.Fatalf("statuses = %d, %d; want 201, 200", status1, status2)
	}
	if first.MessageID != second.MessageID || !second.Duplicate {
		t.Fatalf("first=%+v second=%+v", first, second)
	}
	if n := h.count(`SELECT count(*) FROM messages`); n != 1 {
		t.Fatalf("messages = %d, want 1", n)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox`); n != 1 {
		t.Fatalf("outbox rows = %d, want 1", n)
	}
}

func TestConcurrentSameClientMsgID(t *testing.T) {
	h := newHarness(t)
	alice, _, chatID := h.seedChat()

	const workers = 8
	results := make(chan SendResult, workers)
	for i := 0; i < workers; i++ {
		go func() {
			_, res, err := h.trySend(alice.Token, alice.DeviceID, chatID, "race-key", "race")
			if err != nil {
				t.Errorf("send: %v", err)
			}
			results <- res
		}()
	}
	ids := map[string]bool{}
	for i := 0; i < workers; i++ {
		ids[(<-results).MessageID] = true
	}
	if len(ids) != 1 {
		t.Fatalf("distinct message ids = %d, want 1: %v", len(ids), ids)
	}
	if n := h.count(`SELECT count(*) FROM messages`); n != 1 {
		t.Fatalf("messages = %d, want 1", n)
	}
}

func TestOfflineDeviceRecoversViaSync(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()

	for i := 1; i <= 3; i++ {
		if status, _ := h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("off-%d", i), "offline"); status != http.StatusCreated {
			t.Fatalf("send %d status = %d", i, status)
		}
	}

	ws := h.dial(bob.Token, bob.DeviceID, 0)
	var seqs []int64
	for i := 0; i < 3; i++ {
		ev, ok := ws.next(3 * time.Second)
		if !ok {
			t.Fatalf("event %d not received", i)
		}
		seqs = append(seqs, ev.Seq)
	}
	if fmt.Sprint(seqs) != "[1 2 3]" {
		t.Fatalf("seqs = %v, want [1 2 3]", seqs)
	}

	ws.ack(3)
	waitFor(t, 3*time.Second, "all acked", func() bool {
		return h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND acked_at IS NOT NULL`, bob.DeviceID) == 3
	})
}

func TestDispatcherRestartRedeliversPending(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()

	ctx, cancel := context.WithCancel(context.Background())
	d1 := NewDispatcher(h.store, h.hub, slog.Default()).WithInterval(20 * time.Millisecond)
	go d1.Run(ctx)
	time.Sleep(60 * time.Millisecond)
	cancel() // simulate the process (or dispatcher) dying

	if status, _ := h.send(alice.Token, alice.DeviceID, chatID, "restart-1", "before restart"); status != http.StatusCreated {
		t.Fatalf("send status = %d", status)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND delivered_at IS NULL`, bob.DeviceID); n != 1 {
		t.Fatalf("pending rows = %d, want 1", n)
	}

	ws := h.dial(bob.Token, bob.DeviceID, 0)
	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	d2 := NewDispatcher(h.store, h.hub, slog.Default()).WithInterval(20 * time.Millisecond)
	go d2.Run(ctx2)

	ev, ok := ws.next(3 * time.Second)
	if !ok || ev.Seq != 1 {
		t.Fatalf("event after restart = %+v ok=%v", ev, ok)
	}
}

func TestMessageSurvivesProcessCrashAfterCommit(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()

	// No dispatcher running: this is the state right after a crash that
	// happened after COMMIT but before any push.
	if status, _ := h.send(alice.Token, alice.DeviceID, chatID, "crash-1", "durable"); status != http.StatusCreated {
		t.Fatalf("send status = %d", status)
	}

	// A brand new pool models a restarted process.
	pool2, err := pgxpool.New(context.Background(), testDSN(t))
	if err != nil {
		t.Fatalf("reconnect: %v", err)
	}
	defer pool2.Close()
	store2 := NewStore(pool2)
	engine2 := NewEngine(store2, slog.Default())

	events, head, err := engine2.Sync(context.Background(), Claims{UserID: bob.UserID, DeviceID: bob.DeviceID}, 0, 100)
	if err != nil {
		t.Fatalf("sync after crash: %v", err)
	}
	if head != 1 || len(events) != 1 {
		t.Fatalf("head=%d events=%d, want 1/1", head, len(events))
	}
}

func TestMultipleDevicesGetIndependentSequences(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	alice2, err := NewDevice(context.Background(), h.store, h.secret, alice.UserID, "ios", "Alice iPad")
	if err != nil {
		t.Fatalf("second device: %v", err)
	}

	if status, _ := h.send(alice.Token, alice.DeviceID, chatID, "multi-1", "one"); status != http.StatusCreated {
		t.Fatalf("send 1 = %d", status)
	}
	if status, _ := h.send(alice.Token, alice.DeviceID, chatID, "multi-2", "two"); status != http.StatusCreated {
		t.Fatalf("send 2 = %d", status)
	}

	// Sender device must not receive its own outbox rows.
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1`, alice.DeviceID); n != 0 {
		t.Fatalf("sender outbox rows = %d, want 0", n)
	}
	// Other devices each have their own 1..2 sequence.
	for _, dev := range []string{alice2.DeviceID, bob.DeviceID} {
		var minSeq, maxSeq, cnt int
		err := h.pool.QueryRow(context.Background(), `
			SELECT coalesce(min(seq),0), coalesce(max(seq),0), count(*)
			FROM device_outbox WHERE device_id=$1`, dev).Scan(&minSeq, &maxSeq, &cnt)
		if err != nil {
			t.Fatalf("seq query: %v", err)
		}
		if minSeq != 1 || maxSeq != 2 || cnt != 2 {
			t.Fatalf("device %s seq range %d..%d count %d, want 1..2/2", dev, minSeq, maxSeq, cnt)
		}
	}

	ws2 := h.dial(alice2.Token, alice2.DeviceID, 0)
	d := NewDispatcher(h.store, h.hub, slog.Default())
	h.drain(d, alice2.DeviceID)
	for want := int64(1); want <= 2; want++ {
		ev, ok := ws2.next(3 * time.Second)
		if !ok || ev.Seq != want {
			t.Fatalf("device2 event seq = %d ok=%v, want %d", ev.Seq, ok, want)
		}
	}
}

func TestConcurrentSendsKeepPerDeviceOrder(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	ws := h.dial(bob.Token, bob.DeviceID, 0)

	const total = 40
	done := make(chan struct{}, total)
	for i := 0; i < total; i++ {
		go func(i int) {
			defer func() { done <- struct{}{} }()
			status, _, err := h.trySend(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("conc-%02d", i), "x")
			if err != nil {
				t.Errorf("send %d: %v", i, err)
				return
			}
			if status != http.StatusCreated {
				t.Errorf("send %d status = %d", i, status)
			}
		}(i)
	}
	for i := 0; i < total; i++ {
		<-done
	}

	if n := h.count(`SELECT count(*) FROM messages`); n != total {
		t.Fatalf("messages = %d, want %d", n, total)
	}
	// chat_seq must be a unique contiguous range 1..total.
	var minSeq, maxSeq, distinct int
	if err := h.pool.QueryRow(context.Background(), `
		SELECT min(chat_seq), max(chat_seq), count(DISTINCT chat_seq) FROM messages`).Scan(&minSeq, &maxSeq, &distinct); err != nil {
		t.Fatalf("chat_seq query: %v", err)
	}
	if minSeq != 1 || maxSeq != total || distinct != total {
		t.Fatalf("chat_seq range %d..%d distinct %d", minSeq, maxSeq, distinct)
	}

	d := NewDispatcher(h.store, h.hub, slog.Default())
	h.drain(d, bob.DeviceID)

	var seqs []int64
	for i := 0; i < total; i++ {
		ev, ok := ws.next(5 * time.Second)
		if !ok {
			t.Fatalf("event %d missing (got %v)", i, seqs)
		}
		seqs = append(seqs, ev.Seq)
	}
	for i, s := range seqs {
		if s != int64(i+1) {
			t.Fatalf("delivery seq[%d] = %d, want %d (order violated): %v", i, s, i+1, seqs)
		}
	}
}

func TestGapIsDetectableAndSyncRejectsFutureCursor(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	for i := 1; i <= 3; i++ {
		h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("gap-%d", i), "g")
	}

	// Simulate a lost row: remove seq 2 before the client reconnects.
	if _, err := h.pool.Exec(context.Background(), `
		DELETE FROM device_outbox WHERE device_id=$1 AND seq=2`, bob.DeviceID); err != nil {
		t.Fatalf("delete: %v", err)
	}
	events := h.sync(bob.Token, bob.DeviceID, 0)
	if len(events) != 2 || events[0].Seq != 1 || events[1].Seq != 3 {
		t.Fatalf("events = %+v, want seq 1 and 3", events)
	}
	if !DetectGap(events[0].Seq+1, events[1].Seq) {
		t.Fatal("gap between 1 and 3 not detected")
	}

	// A cursor ahead of head is rejected with 409 sync_gap.
	req, _ := http.NewRequest(http.MethodGet, h.srv.URL+"/poc/v1/sync?since_seq=99", nil)
	req.Header.Set("Authorization", "Bearer "+bob.Token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("sync: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("future cursor status = %d, want 409", resp.StatusCode)
	}
}

func TestAcknowledgementIsIdempotent(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	for i := 1; i <= 2; i++ {
		h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("ack-%d", i), "a")
	}
	ctx := context.Background()
	claims := Claims{UserID: bob.UserID, DeviceID: bob.DeviceID}
	if err := h.engine.Ack(ctx, claims, 2); err != nil {
		t.Fatalf("ack 1: %v", err)
	}
	if err := h.engine.Ack(ctx, claims, 2); err != nil {
		t.Fatalf("ack 2: %v", err)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND acked_at IS NOT NULL`, bob.DeviceID); n != 2 {
		t.Fatalf("acked = %d, want 2", n)
	}
}

// A real client acknowledges over the WebSocket, not over REST. Both paths
// must move the delivery marker and tell the sender exactly once.
func TestAckWithReceiptsTellsTheSenderOnce(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	_, res := h.send(alice.Token, alice.DeviceID, chatID, "receipt-1", "secret text")

	ctx := context.Background()
	claims := Claims{UserID: bob.UserID, DeviceID: bob.DeviceID}
	receipts, err := h.engine.AckWithReceipts(ctx, claims, 1)
	if err != nil {
		t.Fatalf("ack: %v", err)
	}
	if receipts[chatID] != res.ChatSeq {
		t.Fatalf("receipt for %s = %d, want %d", chatID, receipts[chatID], res.ChatSeq)
	}
	if n := h.count(`SELECT count(*) FROM delivery_state WHERE chat_id=$1 AND user_id=$2 AND delivered_seq >= $3`,
		chatID, bob.UserID, res.ChatSeq); n != 1 {
		t.Fatalf("delivery_state row = %d, want 1", n)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, alice.DeviceID); n != 1 {
		t.Fatalf("sender got %d delivered events, want 1", n)
	}
	// The notification must never carry the message body.
	if n := h.count(`SELECT count(*) FROM device_outbox
		WHERE device_id=$1 AND type='chat.delivered' AND payload::text LIKE '%secret text%'`, alice.DeviceID); n != 0 {
		t.Fatalf("delivered event leaked the message text")
	}

	again, err := h.engine.AckWithReceipts(ctx, claims, 1)
	if err != nil {
		t.Fatalf("second ack: %v", err)
	}
	if len(again) != 0 {
		t.Fatalf("repeated ack produced receipts: %+v", again)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND type='chat.delivered'`, alice.DeviceID); n != 1 {
		t.Fatalf("sender got %d delivered events after repeated ack, want 1", n)
	}
}
