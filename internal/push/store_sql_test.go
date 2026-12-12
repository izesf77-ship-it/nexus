package push

// SQL integration tests for Store and Service. They need a migrated database
// and are skipped unless NEXUS_TEST_DATABASE_URL is set, matching the rest of
// the repository.
//
//	export NEXUS_TEST_DATABASE_URL=postgres://postgres@127.0.0.1:55432/nexus_push_test?sslmode=disable
//	go test ./internal/push -run TestSQL -count=1 -v
//
// The tests truncate the push, chat and user tables in that database: point the
// variable at a scratch database, never at a shared development one.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// testULID returns a schema-valid 26-character ULID-shaped id. The users and
// devices tables enforce that pattern, so plain "u1" cannot be inserted.
func testULID(n int) string {
	return fmt.Sprintf("01ARZ3NDEKTSV4RRFFQ69G5F%02d", n%100)
}

type sqlEnv struct {
	store *Store
	pool  *pgxpool.Pool
	ctx   context.Context
}

func newSQLEnv(t *testing.T) *sqlEnv {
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
	t.Cleanup(pool.Close)
	if _, err := pool.Exec(ctx, `TRUNCATE push_notifications, push_voip_tokens,
		push_tokens, chat_members, chats, devices, users CASCADE`); err != nil {
		t.Fatalf("truncate: %v", err)
	}
	return &sqlEnv{store: NewStore(pool), pool: pool, ctx: ctx}
}

func (e *sqlEnv) user(t *testing.T, n int) string {
	t.Helper()
	id := testULID(n)
	if _, err := e.pool.Exec(e.ctx, `
		INSERT INTO users (id, display_name) VALUES ($1, $2)`, id, "user "+id); err != nil {
		t.Fatalf("insert user: %v", err)
	}
	return id
}

func (e *sqlEnv) device(t *testing.T, userID string, n int, platform string) string {
	t.Helper()
	id := testULID(100 + n)
	if _, err := e.pool.Exec(e.ctx, `
		INSERT INTO devices (id, user_id, platform, name) VALUES ($1, $2, $3, $4)`,
		id, userID, platform, "device "+id); err != nil {
		t.Fatalf("insert device: %v", err)
	}
	return id
}

func (e *sqlEnv) alertToken(t *testing.T, deviceID, provider, token, env string) {
	t.Helper()
	if _, err := e.pool.Exec(e.ctx, `
		INSERT INTO push_tokens (device_id, provider, token, environment)
		VALUES ($1, $2, $3, $4)`, deviceID, provider, token, env); err != nil {
		t.Fatalf("insert push token: %v", err)
	}
}

func (e *sqlEnv) voipToken(t *testing.T, deviceID, provider, token, env string) {
	t.Helper()
	if _, err := e.pool.Exec(e.ctx, `
		INSERT INTO push_voip_tokens (device_id, provider, token, environment)
		VALUES ($1, $2, $3, $4)`, deviceID, provider, token, env); err != nil {
		t.Fatalf("insert voip token: %v", err)
	}
}

func (e *sqlEnv) chat(t *testing.T, n int, chatType string, memberUsers ...string) string {
	t.Helper()
	id := testULID(200 + n)
	if _, err := e.pool.Exec(e.ctx, `
		INSERT INTO chats (id, type, created_by) VALUES ($1, $2, $3)`, id, chatType, memberUsers[0]); err != nil {
		t.Fatalf("insert chat: %v", err)
	}
	for _, u := range memberUsers {
		if _, err := e.pool.Exec(e.ctx, `
			INSERT INTO chat_members (chat_id, user_id) VALUES ($1, $2)`, id, u); err != nil {
			t.Fatalf("insert member: %v", err)
		}
	}
	return id
}

func (e *sqlEnv) status(t *testing.T, id int64) (status string, attempts int, lastErr *string) {
	t.Helper()
	if err := e.pool.QueryRow(e.ctx, `
		SELECT status, attempts, last_error FROM push_notifications WHERE id = $1`, id).
		Scan(&status, &attempts, &lastErr); err != nil {
		t.Fatalf("load notification %d: %v", id, err)
	}
	return status, attempts, lastErr
}

// --- tests -----------------------------------------------------------------

func TestSQLEnqueueIsIdempotent(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 1)
	d := e.device(t, u, 1, "ios")
	e.alertToken(t, d, "apns", "token-abcdefghijklmnop", "sandbox")

	n := Notification{UserID: u, DeviceID: d, Kind: KindMessage, ChatID: "chat-opaque-1", MessageID: "msg-opaque-1"}
	id1, created1, err := e.store.Enqueue(e.ctx, n)
	if err != nil || !created1 {
		t.Fatalf("first enqueue: id=%d created=%v err=%v", id1, created1, err)
	}
	// A replayed event (same device, same message) must not create a second row.
	id2, created2, err := e.store.Enqueue(e.ctx, n)
	if err != nil || created2 {
		t.Fatalf("duplicate enqueue: id=%d created=%v err=%v", id2, created2, err)
	}
	if id1 != id2 {
		t.Fatalf("duplicate id = %d, want %d", id1, id2)
	}
	var count int
	if err := e.pool.QueryRow(e.ctx, `SELECT count(*) FROM push_notifications`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Fatalf("rows = %d, want 1", count)
	}

	// The stored payload is exactly the safe dictionary.
	var raw []byte
	if err := e.pool.QueryRow(e.ctx, `SELECT payload FROM push_notifications WHERE id = $1`, id1).Scan(&raw); err != nil {
		t.Fatal(err)
	}
	var payload map[string]string
	if err := json.Unmarshal(raw, &payload); err != nil {
		t.Fatal(err)
	}
	assertKeySet(t, "stored payload", toAnyMap(payload), []string{"chat_id", "kind", "message_id"})

	// Defence in depth: the migration itself refuses content-ish payload keys.
	if _, err := e.pool.Exec(e.ctx, `
		INSERT INTO push_notifications (user_id, device_id, kind, chat_id, message_id, payload, idempotency_key)
		VALUES ($1, $2, 'message', 'chat-opaque-1', 'msg-opaque-1', '{"text":"hello"}'::jsonb, 'forbidden-key')`, u, d); err == nil {
		t.Fatal("database accepted a payload with a text field")
	}
}

func TestSQLClaimSendsThenMarksSent(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 2)
	d := e.device(t, u, 2, "ios")
	e.alertToken(t, d, "apns", "token-abcdefghijklmnop", "production")

	n := Notification{UserID: u, DeviceID: d, Kind: KindMessage, ChatID: "chat-1", MessageID: "msg-1"}
	id, _, err := e.store.Enqueue(e.ctx, n)
	if err != nil {
		t.Fatal(err)
	}
	jobs, err := e.store.Claim(e.ctx, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 1 || jobs[0].ID != id || jobs[0].Attempts != 1 {
		t.Fatalf("jobs = %+v", jobs)
	}
	if jobs[0].Token == nil || jobs[0].Token.Provider != "apns" ||
		jobs[0].Token.Environment != "production" || jobs[0].Token.VoIP {
		t.Fatalf("token = %+v", jobs[0].Token)
	}
	// A second claim must not see the row: it is locked in "sending".
	if again, err := e.store.Claim(e.ctx, 10); err != nil || len(again) != 0 {
		t.Fatalf("second claim = %d jobs, err=%v", len(again), err)
	}
	if err := e.store.MarkSent(e.ctx, id); err != nil {
		t.Fatal(err)
	}
	status, attempts, lastErr := e.status(t, id)
	if status != string(StatusSent) || attempts != 1 || lastErr != nil {
		t.Fatalf("status=%q attempts=%d lastErr=%v", status, attempts, lastErr)
	}
	var sentAt *time.Time
	if err := e.pool.QueryRow(e.ctx, `SELECT sent_at FROM push_notifications WHERE id = $1`, id).Scan(&sentAt); err != nil {
		t.Fatal(err)
	}
	if sentAt == nil {
		t.Fatal("sent_at is null after MarkSent")
	}
	if jobs, err := e.store.Claim(e.ctx, 10); err != nil || len(jobs) != 0 {
		t.Fatalf("sent row was claimed again: %d jobs err=%v", len(jobs), err)
	}
}

func TestSQLRetryBackoffAndDead(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 3)
	d := e.device(t, u, 3, "ios")
	e.alertToken(t, d, "apns", "token-abcdefghijklmnop", "sandbox")
	id, _, err := e.store.Enqueue(e.ctx, Notification{UserID: u, DeviceID: d, Kind: KindMessage, ChatID: "chat-1", MessageID: "msg-1"})
	if err != nil {
		t.Fatal(err)
	}

	if _, err := e.store.Claim(e.ctx, 10); err != nil {
		t.Fatal(err)
	}
	if err := e.store.ScheduleRetry(e.ctx, id, 0, "ServiceUnavailable_503"); err != nil {
		t.Fatal(err)
	}
	status, attempts, lastErr := e.status(t, id)
	if status != string(StatusFailed) || attempts != 1 || lastErr == nil || *lastErr != "ServiceUnavailable_503" {
		t.Fatalf("status=%q attempts=%d lastErr=%v", status, attempts, lastErr)
	}

	jobs, err := e.store.Claim(e.ctx, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 1 || jobs[0].Attempts != 2 {
		t.Fatalf("retry claim = %+v", jobs)
	}
	if err := e.store.MarkDead(e.ctx, id, "token_invalid"); err != nil {
		t.Fatal(err)
	}
	if jobs, err := e.store.Claim(e.ctx, 10); err != nil || len(jobs) != 0 {
		t.Fatalf("dead row was claimed: %d err=%v", len(jobs), err)
	}
	if status, _, lastErr := e.status(t, id); status != string(StatusDead) || lastErr == nil || *lastErr != "token_invalid" {
		t.Fatalf("status=%q lastErr=%v", status, lastErr)
	}
}

func TestSQLReleaseAndRequeueStale(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 4)
	d := e.device(t, u, 4, "android")
	e.alertToken(t, d, "fcm", "token-abcdefghijklmnop", "production")
	id, _, err := e.store.Enqueue(e.ctx, Notification{UserID: u, DeviceID: d, Kind: KindMessage, ChatID: "chat-1", MessageID: "msg-1"})
	if err != nil {
		t.Fatal(err)
	}

	// Release must not consume an attempt: the provider was never contacted.
	if _, err := e.store.Claim(e.ctx, 10); err != nil {
		t.Fatal(err)
	}
	if err := e.store.Release(e.ctx, id, 0); err != nil {
		t.Fatal(err)
	}
	if status, attempts, _ := e.status(t, id); status != string(StatusPending) || attempts != 0 {
		t.Fatalf("after release: status=%q attempts=%d", status, attempts)
	}
	jobs, err := e.store.Claim(e.ctx, 10)
	if err != nil || len(jobs) != 1 || jobs[0].Attempts != 1 {
		t.Fatalf("claim after release = %+v err=%v", jobs, err)
	}

	// A worker that died mid-send leaves status=sending; RequeueStale returns it.
	if _, err := e.pool.Exec(e.ctx, `
		UPDATE push_notifications SET status = 'sending', claimed_at = now() - interval '10 minutes'
		WHERE id = $1`, id); err != nil {
		t.Fatal(err)
	}
	n, err := e.store.RequeueStale(e.ctx, 2*time.Minute)
	if err != nil || n != 1 {
		t.Fatalf("RequeueStale = %d, %v", n, err)
	}
	if status, attempts, _ := e.status(t, id); status != string(StatusPending) || attempts != 0 {
		t.Fatalf("after requeue: status=%q attempts=%d", status, attempts)
	}
}

func TestSQLTokenInvalidationClearsOnlyMatchingTable(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 5)
	d := e.device(t, u, 5, "ios")
	e.alertToken(t, d, "apns", "alert-token-abcdefghij", "sandbox")
	e.voipToken(t, d, "apns", "voip-token-abcdefghij", "sandbox")

	count := func(table string) int {
		var n int
		if err := e.pool.QueryRow(e.ctx, `SELECT count(*) FROM `+table+` WHERE device_id = $1`, d).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}

	// An unregistered *alert* token must not delete the PushKit token.
	if err := e.store.InvalidateToken(e.ctx, d, false); err != nil {
		t.Fatal(err)
	}
	if count("push_tokens") != 0 || count("push_voip_tokens") != 1 {
		t.Fatalf("after alert invalidation: alert=%d voip=%d", count("push_tokens"), count("push_voip_tokens"))
	}
	// And vice versa.
	if err := e.store.InvalidateToken(e.ctx, d, true); err != nil {
		t.Fatal(err)
	}
	if count("push_voip_tokens") != 0 {
		t.Fatal("voip token not deleted")
	}
}

// TestSQLClaimPrefersVoIPTokenForCalls pins the token selection rule: a call
// invite goes to the PushKit token when the device has one; missed calls and
// messages stay on the alert token.
func TestSQLClaimPrefersVoIPTokenForCalls(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 6)
	d := e.device(t, u, 6, "ios")
	e.alertToken(t, d, "apns", "alert-token-abcdefghij", "sandbox")
	e.voipToken(t, d, "apns", "voip-token-abcdefghij", "sandbox")

	if _, _, err := e.store.Enqueue(e.ctx, Notification{UserID: u, DeviceID: d, Kind: KindCall, ChatID: "chat-1", CallID: "call-1"}); err != nil {
		t.Fatal(err)
	}
	jobs, err := e.store.Claim(e.ctx, 10)
	if err != nil || len(jobs) != 1 {
		t.Fatalf("claim call: %d %v", len(jobs), err)
	}
	if jobs[0].Token == nil || !jobs[0].Token.VoIP || jobs[0].Token.Value != "voip-token-abcdefghij" {
		t.Fatalf("call token = %+v, want the voip token", jobs[0].Token)
	}

	if _, _, err := e.store.Enqueue(e.ctx, Notification{UserID: u, DeviceID: d, Kind: KindMissedCall, ChatID: "chat-1", CallID: "call-1"}); err != nil {
		t.Fatal(err)
	}
	jobs, err = e.store.Claim(e.ctx, 10)
	if err != nil || len(jobs) != 1 {
		t.Fatalf("claim missed: %d %v", len(jobs), err)
	}
	if jobs[0].Token == nil || jobs[0].Token.VoIP || jobs[0].Token.Value != "alert-token-abcdefghij" {
		t.Fatalf("missed call token = %+v, want the alert token", jobs[0].Token)
	}

	// Without a voip token, a call falls back to the alert token.
	if err := e.store.InvalidateToken(e.ctx, d, true); err != nil {
		t.Fatal(err)
	}
	if _, _, err := e.store.Enqueue(e.ctx, Notification{UserID: u, DeviceID: d, Kind: KindCall, ChatID: "chat-1", CallID: "call-2"}); err != nil {
		t.Fatal(err)
	}
	jobs, err = e.store.Claim(e.ctx, 10)
	if err != nil || len(jobs) != 1 {
		t.Fatalf("claim fallback: %d %v", len(jobs), err)
	}
	if jobs[0].Token == nil || jobs[0].Token.VoIP || jobs[0].Token.Value != "alert-token-abcdefghij" {
		t.Fatalf("fallback token = %+v", jobs[0].Token)
	}
}

func TestSQLClaimWithoutTokenReturnsNil(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 7)
	d := e.device(t, u, 7, "ios")
	if _, _, err := e.store.Enqueue(e.ctx, Notification{UserID: u, DeviceID: d, Kind: KindMessage, ChatID: "chat-1", MessageID: "msg-1"}); err != nil {
		t.Fatal(err)
	}
	jobs, err := e.store.Claim(e.ctx, 10)
	if err != nil || len(jobs) != 1 {
		t.Fatalf("claim: %d %v", len(jobs), err)
	}
	if jobs[0].Token != nil {
		t.Fatalf("token = %+v, want nil for an unregistered device", jobs[0].Token)
	}
}

func TestSQLTokenRegistrationHelpers(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 8)
	d := e.device(t, u, 8, "ios")

	if err := e.store.UpsertPushToken(e.ctx, d, "apns", "alert-token-abcdefghij", "sandbox"); err != nil {
		t.Fatal(err)
	}
	if err := e.store.UpsertPushToken(e.ctx, d, "apns", "alert-token-2-abcdefghij", ""); err != nil {
		t.Fatal(err)
	}
	var token, env string
	if err := e.pool.QueryRow(e.ctx, `SELECT token, environment FROM push_tokens WHERE device_id = $1`, d).Scan(&token, &env); err != nil {
		t.Fatal(err)
	}
	if token != "alert-token-2-abcdefghij" || env != "production" {
		t.Fatalf("alert token=%q env=%q", token, env)
	}

	if err := e.store.UpsertVoIPToken(e.ctx, d, "apns", "voip-token-abcdefghij", "sandbox"); err != nil {
		t.Fatal(err)
	}
	var voipToken string
	if err := e.pool.QueryRow(e.ctx, `SELECT token FROM push_voip_tokens WHERE device_id = $1`, d).Scan(&voipToken); err != nil {
		t.Fatal(err)
	}
	if voipToken != "voip-token-abcdefghij" {
		t.Fatalf("voip token = %q", voipToken)
	}

	if err := e.store.UpsertVoIPToken(e.ctx, d, "fcm", "voip-token-abcdefghij", ""); err == nil {
		t.Fatal("FCM voip token accepted")
	}
	if err := e.store.UpsertPushToken(e.ctx, d, "apns", "short", ""); err == nil {
		t.Fatal("short token accepted")
	}

	if err := e.store.DeletePushTokens(e.ctx, d); err != nil {
		t.Fatal(err)
	}
	var n int
	if err := e.pool.QueryRow(e.ctx, `
		SELECT (SELECT count(*) FROM push_tokens WHERE device_id = $1) +
		       (SELECT count(*) FROM push_voip_tokens WHERE device_id = $1)`, d).Scan(&n); err != nil {
		t.Fatal(err)
	}
	if n != 0 {
		t.Fatalf("%d tokens left after DeletePushTokens", n)
	}
}

func TestSQLRecipientsAndServiceEnqueue(t *testing.T) {
	e := newSQLEnv(t)
	sender := e.user(t, 10)
	alice := e.user(t, 11)
	bob := e.user(t, 12)
	outsider := e.user(t, 13)

	senderDevice := e.device(t, sender, 10, "android")
	alicePhone := e.device(t, alice, 11, "ios")
	aliceTablet := e.device(t, alice, 12, "ios") // no token: must be skipped
	bobPhone := e.device(t, bob, 13, "android")
	outsiderPhone := e.device(t, outsider, 14, "ios")
	e.alertToken(t, senderDevice, "fcm", "token-sender-abcdefghij", "production")
	e.alertToken(t, alicePhone, "apns", "token-alice1-abcdefghij", "sandbox")
	e.alertToken(t, bobPhone, "fcm", "token-bob-abcdefghij", "production")
	e.alertToken(t, outsiderPhone, "apns", "token-outsider-abcdefgh", "sandbox")

	chatID := e.chat(t, 10, "direct", sender, alice, bob)

	recipients, err := e.store.ChatRecipients(e.ctx, chatID, senderDevice)
	if err != nil {
		t.Fatal(err)
	}
	if len(recipients) != 2 {
		t.Fatalf("recipients = %+v, want alicePhone and bobPhone", recipients)
	}
	seen := map[string]bool{}
	for _, r := range recipients {
		seen[r.DeviceID] = true
	}
	if !seen[alicePhone] || !seen[bobPhone] || seen[aliceTablet] || seen[senderDevice] {
		t.Fatalf("recipients = %+v", recipients)
	}

	svc := NewService(e.store, nil)
	queued, err := svc.NotifyChatMessage(e.ctx, chatID, "msg-service-1", senderDevice)
	if err != nil || queued != 2 {
		t.Fatalf("NotifyChatMessage queued=%d err=%v", queued, err)
	}
	// The same event replayed is a no-op thanks to the derived idempotency key.
	queued, err = svc.NotifyChatMessage(e.ctx, chatID, "msg-service-1", senderDevice)
	if err != nil || queued != 0 {
		t.Fatalf("replayed NotifyChatMessage queued=%d err=%v", queued, err)
	}

	var count int
	if err := e.pool.QueryRow(e.ctx, `
		SELECT count(*) FROM push_notifications
		WHERE kind = 'message' AND message_id = 'msg-service-1'`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 2 {
		t.Fatalf("message notifications = %d, want 2 (one per device)", count)
	}

	// Call invite: addressed to explicit participants, VoIP token preferred.
	if err := e.store.UpsertVoIPToken(e.ctx, alicePhone, "apns", "voip-alice-abcdefghij", "sandbox"); err != nil {
		t.Fatal(err)
	}
	queued, err = svc.NotifyCall(e.ctx, KindCall, chatID, "call-service-1", []string{alice})
	if err != nil || queued != 1 {
		t.Fatalf("NotifyCall queued=%d err=%v", queued, err)
	}
	jobs, err := e.store.Claim(e.ctx, 10)
	if err != nil {
		t.Fatal(err)
	}
	var callJob *Job
	for i := range jobs {
		if jobs[i].Kind == KindCall {
			callJob = &jobs[i]
		}
	}
	if callJob == nil || callJob.Token == nil || !callJob.Token.VoIP {
		t.Fatalf("call job = %+v", callJob)
	}

	if _, err := svc.NotifyCall(e.ctx, KindMessage, chatID, "call-bad", []string{alice}); err == nil {
		t.Fatal("NotifyCall accepted a message kind")
	}
}

func TestSQLPurge(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 20)
	d := e.device(t, u, 20, "ios")
	e.alertToken(t, d, "apns", "token-abcdefghijklmnop", "sandbox")

	ids := make([]int64, 0, 3)
	for i := 0; i < 3; i++ {
		id, _, err := e.store.Enqueue(e.ctx, Notification{
			UserID: u, DeviceID: d, Kind: KindMessage,
			ChatID: "chat-1", MessageID: fmt.Sprintf("msg-%d", i),
		})
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}
	// One sent, one dead, one still pending.
	for _, id := range ids[:2] {
		if _, err := e.store.Claim(e.ctx, 10); err != nil {
			t.Fatal(err)
		}
		if id == ids[0] {
			if err := e.store.MarkSent(e.ctx, id); err != nil {
				t.Fatal(err)
			}
		} else {
			if err := e.store.MarkDead(e.ctx, id, "test"); err != nil {
				t.Fatal(err)
			}
		}
	}
	// Age the finished rows past the retention window.
	if _, err := e.pool.Exec(e.ctx, `
		UPDATE push_notifications SET created_at = now() - interval '60 days'
		WHERE id = ANY($1)`, ids[:2]); err != nil {
		t.Fatal(err)
	}
	n, err := e.store.Purge(e.ctx, time.Now().Add(-30*24*time.Hour))
	if err != nil || n != 2 {
		t.Fatalf("Purge = %d, %v", n, err)
	}
	// The third row was claimed but never finished; it must still exist. Put it
	// back to pending to assert state, then check it was not purged.
	if err := e.store.Release(e.ctx, ids[2], 0); err != nil {
		t.Fatal(err)
	}
	if status, _, _ := e.status(t, ids[2]); status != string(StatusPending) {
		t.Fatalf("pending row status = %q", status)
	}
}

// TestSQLRegistrationValidation guards the helper the API handler should use.
func TestSQLRegistrationValidation(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 21)
	d := e.device(t, u, 21, "ios")
	if err := e.store.UpsertPushToken(e.ctx, d, "windows", "token-abcdefghijklmnop", ""); err == nil {
		t.Fatal("unknown provider accepted")
	}
	if err := e.store.UpsertPushToken(e.ctx, d, "apns", "token-abcdefghijklmnop", "staging"); err == nil {
		t.Fatal("unknown environment accepted")
	}
	if err := e.store.UpsertVoIPToken(e.ctx, d, "apns", "voip-abcdefghijklmnop", "production"); err != nil {
		t.Fatalf("valid voip registration rejected: %v", err)
	}
}

// TestSQLErrorsAreClassifiable keeps the SQL path honest about pgx error
// wrapping: Enqueue on a missing device is an error the caller can log.
func TestSQLErrorOnMissingDevice(t *testing.T) {
	e := newSQLEnv(t)
	u := e.user(t, 22)
	_, _, err := e.store.Enqueue(e.ctx, Notification{
		UserID: u, DeviceID: testULID(999), Kind: KindMessage,
		ChatID: "chat-1", MessageID: "msg-1",
	})
	if err == nil {
		t.Fatal("enqueue for a missing device succeeded")
	}
	if errors.Is(err, ErrNotConfigured) || errors.Is(err, ErrTokenInvalid) {
		t.Fatalf("constraint error misclassified: %v", err)
	}
}
