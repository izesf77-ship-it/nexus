package mvp

import (
	"context"
	"sync"
	"time"
)

// Login is the only endpoint where an unauthenticated caller can make the server
// do expensive work: every attempt runs Argon2id with a 64 MiB working set. Two
// independent defences live here.
//
//  1. attemptLimiter — a fixed-window counter per (address, username) and per
//     address, so guessing is slow for the attacker regardless of how fast the
//     server is.
//  2. argonGate — a semaphore around the Argon2 call itself, so a burst cannot
//     turn into 64 MiB × N of resident memory. Requests queue; past the deadline
//     they get 503 instead of taking the process down.
//
// Both are per-process. With more than one API replica the counters are
// per-replica, which weakens but does not remove the protection; a shared
// counter belongs in Redis when there is a second instance.

type limitKind int

const (
	limitLogin limitKind = iota
	limitRecovery
)

type Limits struct {
	LoginPerSubject    int
	LoginPerAddress    int
	RecoveryPerSubject int
	RecoveryPerAddress int
	Window             time.Duration
	ArgonParallel      int
}

func DefaultLimits() Limits {
	return Limits{
		LoginPerSubject:    10,
		LoginPerAddress:    60,
		RecoveryPerSubject: 10,
		RecoveryPerAddress: 60,
		Window:             10 * time.Minute,
		ArgonParallel:      4,
	}
}

func (l Limits) withDefaults() Limits {
	d := DefaultLimits()
	if l.LoginPerSubject <= 0 {
		l.LoginPerSubject = d.LoginPerSubject
	}
	if l.LoginPerAddress <= 0 {
		l.LoginPerAddress = d.LoginPerAddress
	}
	if l.RecoveryPerSubject <= 0 {
		l.RecoveryPerSubject = d.RecoveryPerSubject
	}
	if l.RecoveryPerAddress <= 0 {
		l.RecoveryPerAddress = d.RecoveryPerAddress
	}
	if l.Window <= 0 {
		l.Window = d.Window
	}
	if l.ArgonParallel <= 0 {
		l.ArgonParallel = d.ArgonParallel
	}
	return l
}

type attemptBucket struct {
	count   int
	resetAt time.Time
}

type attemptLimiter struct {
	mu      sync.Mutex
	buckets map[string]*attemptBucket
	limits  Limits
	now     func() time.Time
}

func newAttemptLimiter(l Limits) *attemptLimiter {
	return &attemptLimiter{
		buckets: make(map[string]*attemptBucket),
		limits:  l.withDefaults(),
		now:     time.Now,
	}
}

// allow records one attempt and reports whether it is within budget. Both the
// subject key and the address key are consumed, so a single account cannot be
// hammered from many addresses and a single address cannot enumerate accounts.
func (l *attemptLimiter) allow(kind limitKind, address, subject string) bool {
	perSubject, perAddress := l.limits.LoginPerSubject, l.limits.LoginPerAddress
	if kind == limitRecovery {
		perSubject, perAddress = l.limits.RecoveryPerSubject, l.limits.RecoveryPerAddress
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	now := l.now()
	l.sweepLocked(now)

	okSubject := l.hitLocked(subjectKey(kind, address, subject), perSubject, now)
	okAddress := l.hitLocked(addressKey(kind, address), perAddress, now)
	return okSubject && okAddress
}

func (l *attemptLimiter) hitLocked(key string, limit int, now time.Time) bool {
	b, found := l.buckets[key]
	if !found || now.After(b.resetAt) {
		l.buckets[key] = &attemptBucket{count: 1, resetAt: now.Add(l.limits.Window)}
		return true
	}
	b.count++
	return b.count <= limit
}

// sweepLocked drops expired buckets so the map is bounded by the number of
// distinct callers in one window rather than by uptime.
func (l *attemptLimiter) sweepLocked(now time.Time) {
	if len(l.buckets) < 4096 {
		return
	}
	for key, b := range l.buckets {
		if now.After(b.resetAt) {
			delete(l.buckets, key)
		}
	}
}

// reset clears all counters. Tests use it to keep one case from spending
// another's budget.
func (l *attemptLimiter) reset() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.buckets = make(map[string]*attemptBucket)
}

func subjectKey(kind limitKind, address, subject string) string {
	if kind == limitRecovery {
		return "r|" + address + "|" + subject
	}
	return "l|" + address + "|" + subject
}

func addressKey(kind limitKind, address string) string {
	if kind == limitRecovery {
		return "R|" + address
	}
	return "L|" + address
}

// argonGate bounds concurrent Argon2id calls. The channel is the queue.
type argonGate struct {
	sem chan struct{}
}

func newArgonGate(n int) *argonGate {
	if n <= 0 {
		n = 1
	}
	return &argonGate{sem: make(chan struct{}, n)}
}

func (g *argonGate) acquire(ctx context.Context) error {
	select {
	case g.sem <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (g *argonGate) release() {
	select {
	case <-g.sem:
	default:
	}
}
