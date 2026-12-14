package mvp

// Lazy direct chat is mostly a client contract (opening a profile must not
// create a chat), but the server side of it is that POST /v1/chats/direct is
// find-or-create and stays idempotent when many devices call it at the same
// time. This test drives the real HTTP handler concurrently from both accounts
// and checks that one pair can never end up with two direct chats.
//
// The server serializes find-or-create per unordered user pair with
// pg_advisory_xact_lock(hashtextextended(least(a,b) || ':' || greatest(a,b), 0))
// inside the transaction that runs the SELECT and (maybe) the INSERT. An
// advisory lock is held until commit or rollback, so a request that waited on
// it must see the row the first request committed. Reversing the direction of
// the request (A->B vs B->A) must map to the same lock key, which is why the
// pair is normalized with least/greatest before hashing.
//
// The test below fires 128 simultaneous requests (64 in each direction) across
// four device sessions per account and two independent Server instances that
// share one PostgreSQL database - the same shape as two API replicas. It then
// pins the database invariants: one canonical chat id returned to every caller,
// exactly one direct chat row, two active members, no orphaned memberships.
// To make the race window real instead of hoping the goroutines line up, the
// test parks the whole burst behind an ACCESS EXCLUSIVE lock on chats and
// releases it in one go; without the pair lock the waiting requests then run
// their SELECT/INSERT together and create duplicates.
// The companion test keeps the rate limiter and trust checks honest: a new
// account still gets only its 20 new chats/day and a blocked account still
// cannot start a conversation, no matter how the requests interleave.

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
)

type directChatResult struct {
	status int
	id     string
	code   string
	err    error
}

type directChatRequest struct {
	baseURL string
	dev     device
	peerID  string
}

// postDirectChat is the raw HTTP call (not e.do) because concurrent calls must
// report their own status instead of failing the test from a goroutine.
func postDirectChat(client *http.Client, req directChatRequest) directChatResult {
	body, err := json.Marshal(map[string]any{"peer_id": req.peerID})
	if err != nil {
		return directChatResult{err: err}
	}
	httpReq, err := http.NewRequest(http.MethodPost, req.baseURL+"/v1/chats/direct", bytes.NewReader(body))
	if err != nil {
		return directChatResult{err: err}
	}
	httpReq.Header.Set("Authorization", "Bearer "+req.dev.Token)
	httpReq.Header.Set("X-Device-Id", req.dev.ID)
	httpReq.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(httpReq)
	if err != nil {
		return directChatResult{err: err}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		var apiErr struct {
			Code string `json:"code"`
		}
		_ = json.NewDecoder(resp.Body).Decode(&apiErr)
		return directChatResult{status: resp.StatusCode, code: apiErr.Code}
	}
	var chat Chat
	if err := json.NewDecoder(resp.Body).Decode(&chat); err != nil {
		return directChatResult{status: resp.StatusCode, err: err}
	}
	return directChatResult{status: resp.StatusCode, id: chat.ID}
}

// newReplica starts a second Server on the same PostgreSQL database with its
// own session, trust and abuse services and its own HTTP listener. Two API
// replicas share nothing in memory; the only common state is the database, so
// a lock that is per-process would not serialize them.
func newReplica(t *testing.T, e *env) string {
	t.Helper()
	replica := NewServer(e.pool, session.New(e.pool, session.DefaultConfig()), e.srv.cfg,
		e.srv.delivery, e.srv.hub, e.srv.blobs)
	httpSrv := httptest.NewServer(replica.Routes())
	t.Cleanup(httpSrv.Close)
	return httpSrv.URL
}

func TestConcurrentCreateDirectChatIsIdempotent(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	ctx := context.Background()

	// A fresh account has NewChatsPerDay=20. To push every one of the 128
	// requests through the transaction (and therefore through the pair lock)
	// instead of having the limiter reject most of them, these two accounts are
	// established (normal level, 100/day, 64 requests each). The limiter itself
	// is covered by TestDirectChatRateLimitAndTrustStillApply below.
	if _, err := e.pool.Exec(ctx, `
		UPDATE account_trust
		SET level = 'normal', score = 60, manual_level = 'normal', updated_at = now()
		WHERE user_id = ANY($1::text[])`, []string{alice.UserID, bob.UserID}); err != nil {
		t.Fatalf("promote test accounts: %v", err)
	}

	aliceDevices := []device{
		e.login(alice, delivery.NewULID(), "Alice iPhone"),
		e.login(alice, delivery.NewULID(), "Alice iPad"),
		e.login(alice, delivery.NewULID(), "Alice laptop"),
		e.login(alice, delivery.NewULID(), "Alice web"),
	}
	bobDevices := []device{
		e.login(bob, delivery.NewULID(), "Bob iPhone"),
		e.login(bob, delivery.NewULID(), "Bob iPad"),
		e.login(bob, delivery.NewULID(), "Bob laptop"),
		e.login(bob, delivery.NewULID(), "Bob web"),
	}

	workers := []string{e.http.URL, newReplica(t, e)}

	// 64 A->B + 64 B->A = 128 simultaneous requests. Direction, API replica and
	// device session all rotate so every combination is exercised in both
	// directions, and every request carries a different X-Device-Id.
	const perDirection = 64
	const total = 2 * perDirection

	// Gate the critical section. The gate connection is separate from the
	// server pool: it holds an ACCESS EXCLUSIVE lock on chats for the whole
	// burst, so every request that reaches find-or-create has to queue at
	// either the pair advisory lock (correct code) or the SELECT/INSERT
	// (the regression we want this test to catch). Releasing the gate lets the
	// whole queue into the critical section at once. A separate connection is
	// used for polling because the server pool may be completely occupied by
	// requests waiting on the gate.
	dsn := os.Getenv("NEXUS_TEST_DATABASE_URL")
	gateConn, err := pgx.Connect(ctx, dsn)
	if err != nil {
		t.Fatalf("gate connect: %v", err)
	}
	t.Cleanup(func() { _ = gateConn.Close(context.Background()) })
	pollConn, err := pgx.Connect(ctx, dsn)
	if err != nil {
		t.Fatalf("poll connect: %v", err)
	}
	t.Cleanup(func() { _ = pollConn.Close(context.Background()) })
	gate, err := gateConn.Begin(ctx)
	if err != nil {
		t.Fatalf("gate begin: %v", err)
	}
	if _, err := gate.Exec(ctx, `LOCK TABLE chats IN ACCESS EXCLUSIVE MODE`); err != nil {
		t.Fatalf("gate lock: %v", err)
	}
	gateOpen := true
	defer func() {
		if gateOpen {
			_ = gate.Rollback(context.Background())
		}
	}()

	client := &http.Client{Timeout: 60 * time.Second}
	results := make(chan directChatResult, total)
	start := make(chan struct{})
	usedDevices := make(map[string]bool)
	var usedMu sync.Mutex
	var wg sync.WaitGroup

	for i := 0; i < total; i++ {
		fromAlice := i%2 == 0
		dev := aliceDevices[(i/4)%len(aliceDevices)]
		peerID := bob.UserID
		if !fromAlice {
			dev = bobDevices[(i/4)%len(bobDevices)]
			peerID = alice.UserID
		}
		call := directChatRequest{
			baseURL: workers[(i/2)%len(workers)],
			dev:     dev,
			peerID:  peerID,
		}
		usedMu.Lock()
		usedDevices[dev.ID] = true
		usedMu.Unlock()

		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			results <- postDirectChat(client, call)
		}()
	}
	close(start)

	// Wait until the burst is actually parked at the critical section. Requests
	// beyond the pool size wait for a connection and are not visible in
	// pg_stat_activity, so the target is the pool's connection count.
	wantBlocked := total
	if max := int(e.pool.Config().MaxConns); max < wantBlocked {
		wantBlocked = max
	}
	deadline := time.Now().Add(20 * time.Second)
	for {
		var blocked int
		if err := pollConn.QueryRow(ctx, `
			SELECT count(*) FROM pg_stat_activity
			WHERE datname = current_database() AND pid <> pg_backend_pid()
			  AND wait_event_type = 'Lock'`).Scan(&blocked); err != nil {
			t.Fatalf("poll lock waiters: %v", err)
		}
		if blocked >= wantBlocked {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("only %d of %d concurrent requests reached the gate", blocked, wantBlocked)
		}
		time.Sleep(5 * time.Millisecond)
	}
	if err := gate.Commit(ctx); err != nil {
		t.Fatalf("release gate: %v", err)
	}
	gateOpen = false
	wg.Wait()
	close(results)

	ids := make(map[string]int)
	successes := 0
	for res := range results {
		if res.err != nil {
			t.Fatalf("concurrent request failed: %v", res.err)
		}
		if res.status != http.StatusOK {
			t.Fatalf("concurrent request status = %d (code %q), want 200", res.status, res.code)
		}
		if res.id == "" {
			t.Fatal("200 response without a chat id")
		}
		ids[res.id]++
		successes++
	}
	if successes != total {
		t.Fatalf("successful responses = %d, want %d", successes, total)
	}
	if len(ids) != 1 {
		t.Fatalf("concurrent create produced %d direct chats, want 1: %v", len(ids), ids)
	}
	if len(usedDevices) != len(aliceDevices)+len(bobDevices) {
		t.Fatalf("device sessions used = %d, want %d", len(usedDevices), len(aliceDevices)+len(bobDevices))
	}
	var canonical string
	for id, n := range ids {
		canonical = id
		if n != total {
			t.Fatalf("canonical chat %s returned %d times, want %d", id, n, total)
		}
	}

	// The pair must have exactly one direct chat, and that row must be the
	// canonical id every caller received.
	var pairDirect int
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chats c
		WHERE c.type = 'direct' AND c.deleted_at IS NULL
		  AND EXISTS (SELECT 1 FROM chat_members m
		              WHERE m.chat_id = c.id AND m.user_id = $1 AND m.left_at IS NULL)
		  AND EXISTS (SELECT 1 FROM chat_members m
		              WHERE m.chat_id = c.id AND m.user_id = $2 AND m.left_at IS NULL)`,
		alice.UserID, bob.UserID).Scan(&pairDirect); err != nil {
		t.Fatalf("count direct chats: %v", err)
	}
	if pairDirect != 1 {
		t.Fatalf("direct chats between the pair = %d, want 1", pairDirect)
	}

	var allDirect int
	if err := e.pool.QueryRow(ctx, `SELECT count(*) FROM chats WHERE type = 'direct'`).Scan(&allDirect); err != nil {
		t.Fatalf("count all direct chats: %v", err)
	}
	if allDirect != 1 {
		t.Fatalf("direct chat rows in the database = %d, want 1", allDirect)
	}

	// Exactly two memberships, both active, both distinct and both belonging to
	// the pair. A duplicate INSERT or a half-committed transaction would leave
	// a one-member chat, a third membership or a leftover row here.
	var members, active, distinctActive, pairActive int
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chat_members WHERE chat_id = $1`, canonical).Scan(&members); err != nil {
		t.Fatalf("count memberships: %v", err)
	}
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chat_members WHERE chat_id = $1 AND left_at IS NULL`, canonical).Scan(&active); err != nil {
		t.Fatalf("count active memberships: %v", err)
	}
	if err := e.pool.QueryRow(ctx, `
		SELECT count(DISTINCT user_id) FROM chat_members
		WHERE chat_id = $1 AND left_at IS NULL`, canonical).Scan(&distinctActive); err != nil {
		t.Fatalf("count distinct active memberships: %v", err)
	}
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chat_members
		WHERE chat_id = $1 AND left_at IS NULL AND user_id IN ($2, $3)`,
		canonical, alice.UserID, bob.UserID).Scan(&pairActive); err != nil {
		t.Fatalf("count pair memberships: %v", err)
	}
	if members != 2 || active != 2 || distinctActive != 2 || pairActive != 2 {
		t.Fatalf("canonical chat memberships: total=%d active=%d distinct_active=%d pair_active=%d, want 2/2/2/2",
			members, active, distinctActive, pairActive)
	}

	// No chat_members row may point at a chat that does not exist, and no
	// direct chat may be left with anything other than two active members.
	var orphanMembers, malformedDirect int
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chat_members m
		LEFT JOIN chats c ON c.id = m.chat_id
		WHERE c.id IS NULL`).Scan(&orphanMembers); err != nil {
		t.Fatalf("count orphan memberships: %v", err)
	}
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chats c
		WHERE c.type = 'direct'
		  AND (SELECT count(*) FROM chat_members m
		       WHERE m.chat_id = c.id AND m.left_at IS NULL) <> 2`).Scan(&malformedDirect); err != nil {
		t.Fatalf("count malformed direct chats: %v", err)
	}
	if orphanMembers != 0 {
		t.Fatalf("orphan chat_members rows = %d, want 0", orphanMembers)
	}
	if malformedDirect != 0 {
		t.Fatalf("direct chats without exactly two active members = %d, want 0", malformedDirect)
	}

	// The limiter is consumed before the pair lock, so every one of the 64
	// requests per account must be reflected in the fixed-window counter. A
	// lost increment under concurrency would let clients exceed their budget.
	for _, userID := range []string{alice.UserID, bob.UserID} {
		var used int
		if err := e.pool.QueryRow(ctx, `
			SELECT coalesce(sum(count), 0) FROM usage_counters
			WHERE subject = 'u:' || $1 AND bucket = 'chat:day'`, userID).Scan(&used); err != nil {
			t.Fatalf("read chat counter: %v", err)
		}
		if used != perDirection {
			t.Fatalf("chat:day counter for %s = %d, want %d", userID, used, perDirection)
		}
	}
}

func TestDirectChatRateLimitAndTrustStillApply(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	a2 := e.login(alice, delivery.NewULID(), "Alice laptop")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	b2 := e.login(bob, delivery.NewULID(), "Bob laptop")

	replicaURL := newReplica(t, e)
	workers := []string{e.http.URL, replicaURL}
	aliceDevices := []device{a1, a2}
	bobDevices := []device{b1, b2}

	// Fresh accounts are at LevelNew, whose NewChatsPerDay is 20. Send 30
	// simultaneous requests per direction: the first 20 per account must create
	// or reuse the one chat, the rest must be refused with 429, and the pair
	// must still have exactly one direct chat afterwards.
	const perDirection = 30
	const total = 2 * perDirection
	client := &http.Client{Timeout: 60 * time.Second}
	results := make(chan directChatResult, total)
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < total; i++ {
		fromAlice := i%2 == 0
		dev := aliceDevices[(i/2)%len(aliceDevices)]
		peerID := bob.UserID
		if !fromAlice {
			dev = bobDevices[(i/2)%len(bobDevices)]
			peerID = alice.UserID
		}
		call := directChatRequest{baseURL: workers[(i/2)%len(workers)], dev: dev, peerID: peerID}
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			results <- postDirectChat(client, call)
		}()
	}
	close(start)
	wg.Wait()
	close(results)

	allowed, limited := 0, 0
	limitedByCode := map[string]int{}
	ids := map[string]int{}
	for res := range results {
		if res.err != nil {
			t.Fatalf("concurrent request failed: %v", res.err)
		}
		switch res.status {
		case http.StatusOK:
			allowed++
			ids[res.id]++
		case http.StatusTooManyRequests:
			limited++
			limitedByCode[res.code]++
		default:
			t.Fatalf("unexpected status %d (code %q)", res.status, res.code)
		}
	}
	if allowed != 2*20 {
		t.Fatalf("allowed requests = %d, want 40 (20 per fresh account)", allowed)
	}
	if limited != total-2*20 {
		t.Fatalf("rate-limited requests = %d, want %d", limited, total-2*20)
	}
	if limitedByCode["too_many_attempts"] != limited {
		t.Fatalf("rate-limited responses with code too_many_attempts = %d, want %d: %v",
			limitedByCode["too_many_attempts"], limited, limitedByCode)
	}
	if len(ids) != 1 {
		t.Fatalf("allowed requests produced %d distinct chat ids, want 1: %v", len(ids), ids)
	}

	var direct int
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chats c
		WHERE c.type = 'direct'
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $1 AND m.left_at IS NULL)
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $2 AND m.left_at IS NULL)`,
		alice.UserID, bob.UserID).Scan(&direct); err != nil {
		t.Fatalf("count direct chats: %v", err)
	}
	if direct != 1 {
		t.Fatalf("direct chats between the rate-limited pair = %d, want 1", direct)
	}

	for _, userID := range []string{alice.UserID, bob.UserID} {
		var used, violations int
		if err := e.pool.QueryRow(ctx, `
			SELECT coalesce(sum(count), 0) FROM usage_counters
			WHERE subject = 'u:' || $1 AND bucket = 'chat:day'`, userID).Scan(&used); err != nil {
			t.Fatalf("read chat counter: %v", err)
		}
		if used != perDirection {
			t.Fatalf("chat:day counter for %s = %d, want %d (every attempt counts)", userID, used, perDirection)
		}
		if err := e.pool.QueryRow(ctx, `
			SELECT count(*) FROM security_events
			WHERE user_id = $1 AND kind = 'rate_limited_chat'`, userID).Scan(&violations); err != nil {
			t.Fatalf("count rate-limit violations: %v", err)
		}
		if violations != perDirection-20 {
			t.Fatalf("rate_limited_chat events for %s = %d, want %d", userID, violations, perDirection-20)
		}
	}

	// Trust/safety checks must still run before the transaction: a block in
	// either direction refuses the conversation, and a blocked account level
	// refuses to start chats. Neither case may leave a chat row behind.
	carol := e.register("carol")
	david := e.register("david")
	c1 := e.login(carol, delivery.NewULID(), "Carol iPhone")
	d1 := e.login(david, delivery.NewULID(), "David iPhone")
	e.do(http.MethodPost, "/v1/blocks/"+carol.UserID, d1.Token, d1.ID, nil, http.StatusOK, nil)

	for _, pair := range []struct {
		dev    device
		peerID string
	}{
		{c1, david.UserID},
		{d1, carol.UserID},
	} {
		res := postDirectChat(client, directChatRequest{baseURL: workers[0], dev: pair.dev, peerID: pair.peerID})
		if res.err != nil {
			t.Fatalf("blocked pair request failed: %v", res.err)
		}
		if res.status != http.StatusForbidden || res.code != "blocked" {
			t.Fatalf("blocked pair request = status %d code %q, want 403 blocked", res.status, res.code)
		}
	}

	evelyn := e.register("evelyn")
	frank := e.register("frank")
	ev1 := e.login(evelyn, delivery.NewULID(), "Evelyn iPhone")
	if _, err := e.pool.Exec(ctx, `UPDATE users SET status = 'suspended' WHERE id = $1`, evelyn.UserID); err != nil {
		t.Fatalf("suspend account: %v", err)
	}
	if _, err := e.srv.trust.Recompute(ctx, evelyn.UserID); err != nil {
		t.Fatalf("recompute trust: %v", err)
	}
	res := postDirectChat(client, directChatRequest{baseURL: workers[0], dev: ev1, peerID: frank.UserID})
	if res.err != nil {
		t.Fatalf("blocked account request failed: %v", res.err)
	}
	if res.status != http.StatusForbidden || res.code != "account_blocked" {
		t.Fatalf("blocked account request = status %d code %q, want 403 account_blocked", res.status, res.code)
	}

	var stray int
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM chats c
		WHERE c.type = 'direct'
		  AND ((EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $1)
		        AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $2))
		    OR (EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $3)
		        AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $4)))`,
		carol.UserID, david.UserID, evelyn.UserID, frank.UserID).Scan(&stray); err != nil {
		t.Fatalf("count stray direct chats: %v", err)
	}
	if stray != 0 {
		t.Fatalf("refused conversations left %d direct chat rows behind, want 0", stray)
	}
}
