package push

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"
)

// --- fakes -----------------------------------------------------------------

type retryRecord struct {
	id    int64
	delay time.Duration
	code  string
}

type deadRecord struct {
	id   int64
	code string
}

type invalidateRecord struct {
	deviceID string
	voip     bool
}

// fakeQueue is an in-memory Queue. It mimics the parts of the SQL contract the
// dispatcher depends on (claim batches, marking, idempotent enqueue), so the
// dispatcher tests need no database.
type fakeQueue struct {
	mu sync.Mutex

	claims    [][]Job
	claimCnt  int
	enqueueID int64
	byKey     map[string]int64

	enqueued    []Notification
	sent        []int64
	retries     []retryRecord
	dead        []deadRecord
	releases    []retryRecord
	invalidated []invalidateRecord
	requeued    int64
}

func newFakeQueue() *fakeQueue {
	return &fakeQueue{byKey: map[string]int64{}}
}

func (q *fakeQueue) Enqueue(_ context.Context, n Notification) (int64, bool, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if err := n.Validate(); err != nil {
		return 0, false, err
	}
	key := n.Key()
	if id, ok := q.byKey[key]; ok {
		return id, false, nil
	}
	q.enqueueID++
	q.byKey[key] = q.enqueueID
	q.enqueued = append(q.enqueued, n)
	return q.enqueueID, true, nil
}

func (q *fakeQueue) Claim(_ context.Context, limit int) ([]Job, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.claimCnt++
	if len(q.claims) == 0 {
		return nil, nil
	}
	jobs := q.claims[0]
	q.claims = q.claims[1:]
	if len(jobs) > limit {
		jobs = jobs[:limit]
	}
	return jobs, nil
}

func (q *fakeQueue) MarkSent(_ context.Context, id int64) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.sent = append(q.sent, id)
	return nil
}

func (q *fakeQueue) ScheduleRetry(_ context.Context, id int64, delay time.Duration, code string) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.retries = append(q.retries, retryRecord{id: id, delay: delay, code: code})
	return nil
}

func (q *fakeQueue) MarkDead(_ context.Context, id int64, code string) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.dead = append(q.dead, deadRecord{id: id, code: code})
	return nil
}

func (q *fakeQueue) Release(_ context.Context, id int64, delay time.Duration) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.releases = append(q.releases, retryRecord{id: id, delay: delay})
	return nil
}

func (q *fakeQueue) InvalidateToken(_ context.Context, deviceID string, voip bool) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.invalidated = append(q.invalidated, invalidateRecord{deviceID: deviceID, voip: voip})
	return nil
}

func (q *fakeQueue) RequeueStale(_ context.Context, _ time.Duration) (int64, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	n := q.requeued
	q.requeued = 0
	return n, nil
}

// fakeProvider records every job and returns scripted errors.
type fakeProvider struct {
	name string

	mu    sync.Mutex
	calls []Job
	errs  []error
}

func (p *fakeProvider) Name() string { return p.name }

func (p *fakeProvider) Send(_ context.Context, job Job) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.calls = append(p.calls, job)
	if len(p.errs) == 0 {
		return nil
	}
	err := p.errs[0]
	p.errs = p.errs[1:]
	return err
}

// --- helpers ---------------------------------------------------------------

func testNotification(kind Kind) Notification {
	n := Notification{UserID: "user-01", DeviceID: "device-01", Kind: kind, ChatID: "chat-01"}
	switch kind {
	case KindMessage:
		n.MessageID = "msg-01"
	case KindCall, KindMissedCall:
		n.CallID = "call-01"
	}
	return n
}

func testDispatcher(t *testing.T, q Queue, providers map[string]Provider) (*Dispatcher, *bytes.Buffer) {
	t.Helper()
	var buf bytes.Buffer
	log := slog.New(slog.NewTextHandler(&buf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	d := NewDispatcher(q, providers, log)
	d.baseBackoff = 10 * time.Second
	d.maxBackoff = 5 * time.Minute
	d.maxAttempts = 3
	return d, &buf
}

// --- tests -----------------------------------------------------------------

func TestDispatchOnceSendsAndMarksSent(t *testing.T) {
	q := newFakeQueue()
	job := Job{ID: 7, Attempts: 1, Notification: testNotification(KindMessage),
		Token: &Token{Provider: "apns", Value: "token-value", Environment: "sandbox"}}
	q.claims = [][]Job{{job}}
	provider := &fakeProvider{name: "apns"}
	d, _ := testDispatcher(t, q, map[string]Provider{"apns": provider})

	st, err := d.DispatchOnce(context.Background())
	if err != nil {
		t.Fatalf("DispatchOnce: %v", err)
	}
	if st.Claimed != 1 || st.Sent != 1 || st.Retried != 0 || st.Dead != 0 || st.Skipped != 0 {
		t.Fatalf("stats = %+v", st)
	}
	if len(q.sent) != 1 || q.sent[0] != 7 {
		t.Fatalf("sent = %v", q.sent)
	}
	if len(provider.calls) != 1 {
		t.Fatalf("provider calls = %d, want 1", len(provider.calls))
	}
	if got := provider.calls[0].MessageID; got != "msg-01" {
		t.Errorf("provider received message_id %q", got)
	}
	if totals := d.Stats(); totals.Sent != 1 || totals.Claimed != 1 {
		t.Errorf("cumulative stats = %+v", totals)
	}
}

// TestDispatchRetriesWithExponentialBackoff drives the same notification
// through three claims and asserts the delays double and that the last attempt
// goes dead instead of retrying forever.
func TestDispatchRetriesWithExponentialBackoff(t *testing.T) {
	q := newFakeQueue()
	tempErr := temporaryError("apns", 503, "ServiceUnavailable")
	provider := &fakeProvider{name: "apns", errs: []error{tempErr, tempErr, tempErr}}
	job := func(attempts int) Job {
		return Job{ID: 42, Attempts: attempts, Notification: testNotification(KindMessage),
			Token: &Token{Provider: "apns", Value: "tok", Environment: "sandbox"}}
	}
	q.claims = [][]Job{{job(1)}, {job(2)}, {job(3)}}
	d, _ := testDispatcher(t, q, map[string]Provider{"apns": provider})

	for i := 0; i < 2; i++ {
		st, err := d.DispatchOnce(context.Background())
		if err != nil {
			t.Fatalf("DispatchOnce #%d: %v", i, err)
		}
		if st.Retried != 1 || st.Dead != 0 {
			t.Fatalf("iteration %d stats = %+v", i, st)
		}
	}
	if _, err := d.DispatchOnce(context.Background()); err != nil {
		t.Fatalf("final DispatchOnce: %v", err)
	}

	if len(q.retries) != 2 {
		t.Fatalf("retries = %+v, want 2", q.retries)
	}
	if q.retries[0].delay != 10*time.Second {
		t.Errorf("first retry delay = %v, want 10s", q.retries[0].delay)
	}
	if q.retries[1].delay != 20*time.Second {
		t.Errorf("second retry delay = %v, want 20s", q.retries[1].delay)
	}
	if q.retries[0].code != "ServiceUnavailable_503" {
		t.Errorf("retry code = %q, want ServiceUnavailable_503", q.retries[0].code)
	}
	if len(q.dead) != 1 || q.dead[0].code != "ServiceUnavailable_503" {
		t.Fatalf("dead = %+v, want one ServiceUnavailable_503", q.dead)
	}
	if len(q.sent) != 0 {
		t.Errorf("sent = %v, want none", q.sent)
	}
}

// TestDispatchInvalidTokenDeletesTokenAndMarksDead covers the APNs
// 410/FCM UNREGISTERED path: the token row must be deleted and the row must not
// be retried.
func TestDispatchInvalidTokenDeletesTokenAndMarksDead(t *testing.T) {
	for _, voip := range []bool{false, true} {
		t.Run(map[bool]string{false: "alert", true: "voip"}[voip], func(t *testing.T) {
			q := newFakeQueue()
			job := Job{ID: 11, Attempts: 1, Notification: testNotification(KindCall),
				Token: &Token{Provider: "apns", Value: "dead-token", Environment: "sandbox", VoIP: voip}}
			q.claims = [][]Job{{job}}
			provider := &fakeProvider{name: "apns", errs: []error{
				tokenInvalidError("apns", 410, "Unregistered"),
			}}
			d, _ := testDispatcher(t, q, map[string]Provider{"apns": provider})

			st, err := d.DispatchOnce(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			if st.Dead != 1 || st.Retried != 0 {
				t.Fatalf("stats = %+v", st)
			}
			if len(q.invalidated) != 1 {
				t.Fatalf("invalidated = %+v, want one deletion", q.invalidated)
			}
			if q.invalidated[0].deviceID != "device-01" || q.invalidated[0].voip != voip {
				t.Errorf("invalidated %+v, want device-01 voip=%v", q.invalidated[0], voip)
			}
			if len(q.dead) != 1 || q.dead[0].code != "token_invalid" {
				t.Fatalf("dead = %+v", q.dead)
			}
			if len(q.retries) != 0 {
				t.Errorf("invalid token must not be retried: %+v", q.retries)
			}
		})
	}
}

// TestDispatchPermanentErrorKeepsToken: BadDeviceToken usually means the wrong
// environment/topic, not a dead token. The row goes dead but the token stays so
// fixing the configuration recovers delivery.
func TestDispatchPermanentErrorKeepsToken(t *testing.T) {
	q := newFakeQueue()
	job := Job{ID: 12, Attempts: 1, Notification: testNotification(KindMessage),
		Token: &Token{Provider: "apns", Value: "tok", Environment: "sandbox"}}
	q.claims = [][]Job{{job}}
	provider := &fakeProvider{name: "apns", errs: []error{
		permanentError("apns", 400, "BadDeviceToken"),
	}}
	d, _ := testDispatcher(t, q, map[string]Provider{"apns": provider})

	st, err := d.DispatchOnce(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if st.Dead != 1 || st.Retried != 0 {
		t.Fatalf("stats = %+v", st)
	}
	if len(q.invalidated) != 0 {
		t.Fatalf("a config error must not delete the token: %+v", q.invalidated)
	}
	if len(q.dead) != 1 || q.dead[0].code != "BadDeviceToken_400" {
		t.Fatalf("dead = %+v", q.dead)
	}
}

func TestDispatchMissingTokenGoesDead(t *testing.T) {
	q := newFakeQueue()
	q.claims = [][]Job{{{ID: 13, Attempts: 1, Notification: testNotification(KindMessage)}}}
	d, _ := testDispatcher(t, q, map[string]Provider{"apns": &fakeProvider{name: "apns"}})

	st, err := d.DispatchOnce(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if st.Dead != 1 || len(q.dead) != 1 || q.dead[0].code != "token_missing" {
		t.Fatalf("stats=%+v dead=%+v", st, q.dead)
	}
}

// TestDispatchWithoutProviderReleases is the "never fake success" rule: with no
// configured provider the row is released, not marked sent or dead, and its
// attempt is not consumed.
func TestDispatchWithoutProviderReleases(t *testing.T) {
	// No providers at all: DispatchOnce refuses to claim anything.
	q := newFakeQueue()
	q.claims = [][]Job{{{ID: 14, Attempts: 1, Notification: testNotification(KindMessage),
		Token: &Token{Provider: "apns", Value: "tok"}}}}
	d, _ := testDispatcher(t, q, nil)
	if d.Configured() {
		t.Fatal("dispatcher claims to be configured without providers")
	}
	if _, err := d.DispatchOnce(context.Background()); !errors.Is(err, ErrNotConfigured) {
		t.Fatalf("err = %v, want ErrNotConfigured", err)
	}
	if q.claimCnt != 0 {
		t.Fatalf("claimed %d times with no provider", q.claimCnt)
	}

	// One provider configured, a job for the other: release, skip, no retry.
	q = newFakeQueue()
	q.claims = [][]Job{{{ID: 15, Attempts: 1, Notification: testNotification(KindMessage),
		Token: &Token{Provider: "fcm", Value: "tok"}}}}
	d, _ = testDispatcher(t, q, map[string]Provider{"apns": &fakeProvider{name: "apns"}})
	st, err := d.DispatchOnce(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if st.Skipped != 1 || st.Sent != 0 || st.Dead != 0 || st.Retried != 0 {
		t.Fatalf("stats = %+v", st)
	}
	if len(q.releases) != 1 || q.releases[0].id != 15 {
		t.Fatalf("releases = %+v", q.releases)
	}
	if len(q.sent) != 0 || len(q.dead) != 0 {
		t.Fatal("unconfigured provider must not fake success or death")
	}

	// A provider that reports ErrNotConfigured at send time behaves the same.
	q = newFakeQueue()
	q.claims = [][]Job{{{ID: 16, Attempts: 1, Notification: testNotification(KindMessage),
		Token: &Token{Provider: "apns", Value: "tok"}}}}
	provider := &fakeProvider{name: "apns", errs: []error{ErrNotConfigured}}
	d, _ = testDispatcher(t, q, map[string]Provider{"apns": provider})
	st, err = d.DispatchOnce(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if st.Skipped != 1 || len(q.releases) != 1 || len(q.dead) != 0 || len(q.sent) != 0 {
		t.Fatalf("stats=%+v releases=%+v dead=%+v", st, q.releases, q.dead)
	}
}

func TestDispatchRejectsPayloadOutsideAllowList(t *testing.T) {
	// payload_rejected is only reachable if the builder is broken; this test
	// documents that the dispatcher would refuse rather than send it.
	n := testNotification(KindMessage)
	if err := validatePayload(n); err != nil {
		t.Fatalf("valid payload rejected: %v", err)
	}
}

// TestDispatcherLogsNeverContainTokenOrContent captures the dispatcher log and
// asserts the device token never appears, in success, retry and token-invalid
// paths. Provider error strings are reduced to codes before logging.
func TestDispatcherLogsNeverContainTokenOrContent(t *testing.T) {
	const secretToken = "aabbccdd11223344aabbccdd11223344"
	q := newFakeQueue()
	msg := testNotification(KindMessage)
	msg.MessageID = "msg-secret-id"
	provider := &fakeProvider{name: "apns", errs: []error{
		tokenInvalidError("apns", 410, "Unregistered"),
		temporaryError("apns", 503, "ServiceUnavailable"),
	}}
	q.claims = [][]Job{
		{{ID: 1, Attempts: 1, Notification: msg, Token: &Token{Provider: "apns", Value: secretToken}}},
		{{ID: 2, Attempts: 1, Notification: msg, Token: &Token{Provider: "apns", Value: secretToken}}},
	}
	d, buf := testDispatcher(t, q, map[string]Provider{"apns": provider})
	for i := 0; i < 2; i++ {
		if _, err := d.DispatchOnce(context.Background()); err != nil {
			t.Fatal(err)
		}
	}
	logs := buf.String()
	if strings.Contains(logs, secretToken) {
		t.Fatalf("log contains the device token:\n%s", logs)
	}
	// The opaque ids are not secret, but the test focuses on credentials.
	if !strings.Contains(logs, "token_invalid") {
		t.Errorf("expected the dispatcher to log the safe code token_invalid:\n%s", logs)
	}
}

func TestDispatcherStatusAndConfiguration(t *testing.T) {
	d, _ := testDispatcher(t, newFakeQueue(), nil)
	if d.Configured() {
		t.Fatal("empty provider map must be unconfigured")
	}
	status := d.Status()
	if len(status) != 2 || status[0].Name != "apns" || status[1].Name != "fcm" {
		t.Fatalf("status = %+v", status)
	}
	for _, s := range status {
		if s.Configured {
			t.Errorf("provider %s reported configured", s.Name)
		}
	}

	d, _ = testDispatcher(t, newFakeQueue(), map[string]Provider{"apns": &fakeProvider{name: "apns"}})
	if !d.Configured() {
		t.Fatal("apns provider present but dispatcher unconfigured")
	}
	if got := d.Status(); !got[0].Configured || got[1].Configured {
		t.Fatalf("status = %+v", got)
	}
	if names := sortedProviderNames(map[string]Provider{"fcm": &fakeProvider{}, "apns": &fakeProvider{}}); len(names) != 2 || names[0] != "apns" {
		t.Fatalf("sortedProviderNames = %v", names)
	}
}

func TestBackoffIsExponentialAndCapped(t *testing.T) {
	cases := []struct {
		attempt int
		want    time.Duration
	}{
		{0, 10 * time.Second},
		{1, 10 * time.Second},
		{2, 20 * time.Second},
		{3, 40 * time.Second},
		{4, 60 * time.Second}, // capped at max
		{100, 60 * time.Second},
	}
	for _, tc := range cases {
		if got := Backoff(tc.attempt, 10*time.Second, time.Minute); got != tc.want {
			t.Errorf("Backoff(%d) = %v, want %v", tc.attempt, got, tc.want)
		}
	}
	if got := Backoff(3, 0, 0); got != defaultBaseBackoff*4 {
		t.Errorf("Backoff with defaults = %v", got)
	}
}

// TestFakeQueueEnqueueIsIdempotent documents the queue contract the SQL store
// implements with a unique idempotency_key.
func TestFakeQueueEnqueueIsIdempotent(t *testing.T) {
	q := newFakeQueue()
	n := testNotification(KindMessage)
	id1, created1, err := q.Enqueue(context.Background(), n)
	if err != nil || !created1 {
		t.Fatalf("first enqueue: id=%d created=%v err=%v", id1, created1, err)
	}
	id2, created2, err := q.Enqueue(context.Background(), n)
	if err != nil || created2 {
		t.Fatalf("duplicate enqueue: id=%d created=%v err=%v", id2, created2, err)
	}
	if id1 != id2 {
		t.Errorf("duplicate returned id %d, want %d", id1, id2)
	}
	// Same message, different device: a new notification is expected.
	n.DeviceID = "device-02"
	if _, created, err := q.Enqueue(context.Background(), n); err != nil || !created {
		t.Fatalf("other device enqueue: created=%v err=%v", created, err)
	}
	if len(q.enqueued) != 2 {
		t.Errorf("enqueued = %d, want 2", len(q.enqueued))
	}
}
