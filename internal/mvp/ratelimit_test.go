package mvp

import (
	"context"
	"net/http"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// TestLoginRateLimit is the end-to-end version of the DoS fix: the eleventh
// failed sign-in from the same address for the same username is refused before
// it reaches Argon2.
func TestLoginRateLimit(t *testing.T) {
	e := newEnv(t)
	acc := e.register("rate_limited")

	body := map[string]any{
		"username":    acc.Username,
		"auth_secret": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
		"device": map[string]any{
			"device_id":   newULID(),
			"public_key":  "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
			"certificate": "",
			"issued_at":   time.Now().UTC().Format(time.RFC3339),
			"platform":    "ios",
			"name":        "iPhone",
		},
	}
	limit := e.srv.cfg.Limits.LoginPerSubject
	for i := 0; i < limit; i++ {
		e.do(http.MethodPost, "/v1/auth/login", "", "", body, http.StatusUnauthorized, nil)
	}
	e.do(http.MethodPost, "/v1/auth/login", "", "", body, http.StatusTooManyRequests, nil)
}

// TestRecoveryFetchRateLimit covers the unauthenticated endpoint. It must not be
// a free oracle for guessing keys.
func TestRecoveryFetchRateLimit(t *testing.T) {
	e := newEnv(t)
	acc := e.register("rate_limited_recovery")

	body := map[string]any{
		"username":    acc.Username,
		"auth_secret": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
	}
	limit := e.srv.cfg.Limits.RecoveryPerSubject
	for i := 0; i < limit; i++ {
		e.do(http.MethodPost, "/v1/recovery/fetch", "", "", body, http.StatusUnauthorized, nil)
	}
	e.do(http.MethodPost, "/v1/recovery/fetch", "", "", body, http.StatusTooManyRequests, nil)
}

// TestLimiterIsolatesSubjects makes sure one noisy account cannot lock out
// another, and that a different address gets its own budget.
func TestLimiterIsolatesSubjects(t *testing.T) {
	l := newAttemptLimiter(Limits{LoginPerSubject: 2, LoginPerAddress: 100, Window: time.Minute})
	now := time.Now()
	l.now = func() time.Time { return now }

	if !l.allow(limitLogin, "10.0.0.1", "anna") || !l.allow(limitLogin, "10.0.0.1", "anna") {
		t.Fatal("first two attempts must pass")
	}
	if l.allow(limitLogin, "10.0.0.1", "anna") {
		t.Fatal("third attempt must be refused")
	}
	if !l.allow(limitLogin, "10.0.0.1", "boris") {
		t.Fatal("another subject must keep its own budget")
	}
	if !l.allow(limitLogin, "10.0.0.2", "anna") {
		t.Fatal("another address must keep its own budget")
	}

	// The window is fixed, not sliding: after it elapses the counter resets.
	now = now.Add(61 * time.Second)
	if !l.allow(limitLogin, "10.0.0.1", "anna") {
		t.Fatal("budget must come back after the window")
	}
}

// TestArgonGateBoundsConcurrency asserts the semaphore actually serialises the
// expensive call: without it, twenty simultaneous logins allocate 1.3 GB.
func TestArgonGateBoundsConcurrency(t *testing.T) {
	gate := newArgonGate(3)
	var live, peak int32
	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := gate.acquire(context.Background()); err != nil {
				t.Errorf("acquire: %v", err)
				return
			}
			defer gate.release()
			n := atomic.AddInt32(&live, 1)
			for {
				old := atomic.LoadInt32(&peak)
				if n <= old || atomic.CompareAndSwapInt32(&peak, old, n) {
					break
				}
			}
			time.Sleep(2 * time.Millisecond)
			atomic.AddInt32(&live, -1)
		}()
	}
	wg.Wait()
	if peak > 3 {
		t.Fatalf("peak concurrency %d, want <= 3", peak)
	}
	if peak == 0 {
		t.Fatal("nothing ran")
	}
}

// TestArgonGateHonoursContext checks that a saturated gate returns instead of
// hanging forever.
func TestArgonGateHonoursContext(t *testing.T) {
	gate := newArgonGate(1)
	if err := gate.acquire(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer gate.release()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if err := gate.acquire(ctx); err == nil {
		t.Fatal("acquire must fail once the deadline passes")
	}
}
