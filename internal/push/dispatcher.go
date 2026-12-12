package push

import (
	"context"
	"errors"
	"log/slog"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

// Default dispatch knobs. They are overridable through Config/FromEnv.
const (
	defaultWorkers     = 2
	defaultBatch       = 50
	defaultInterval    = time.Second
	defaultMaxAttempts = 8
	defaultSendTimeout = 10 * time.Second
	defaultStaleAfter  = 2 * time.Minute
	defaultBaseBackoff = 15 * time.Second
	defaultMaxBackoff  = 30 * time.Minute
	defaultRetention   = 30 * 24 * time.Hour
	maintenanceEvery   = time.Minute
)

// Stats is a snapshot of what one or more dispatch iterations did.
type Stats struct {
	Claimed int64
	Sent    int64
	Retried int64
	Dead    int64
	// Skipped counts rows released because their provider is not configured.
	// They are not failures: the queue keeps them pending.
	Skipped int64
}

// ProviderStatus is a secret-free view for health endpoints and logs.
type ProviderStatus struct {
	Name       string
	Configured bool
}

// Purger is implemented by *Store to delete old finished rows. The dispatcher
// uses it when available; the queue interface stays minimal so tests can
// substitute a fake.
type Purger interface {
	Purge(ctx context.Context, before time.Time) (int64, error)
}

// Dispatcher claims queued notifications and sends them through the configured
// providers. It is the only component that talks to APNs/FCM.
//
// Delivery policy:
//   - success -> sent
//   - unregistered token (APNs 410, FCM UNREGISTERED) -> delete token, dead
//   - other permanent provider error -> dead (retrying cannot help)
//   - transient error -> failed with exponential backoff, then dead after
//     MaxAttempts
//   - provider not configured -> release (pending again), never fake success
//
// It is safe to run several dispatchers, in one process or in several API
// instances: rows are claimed with FOR UPDATE SKIP LOCKED.
type Dispatcher struct {
	queue     Queue
	providers map[string]Provider
	log       *slog.Logger

	workers     int
	batch       int
	interval    time.Duration
	maxAttempts int
	sendTimeout time.Duration
	staleAfter  time.Duration
	baseBackoff time.Duration
	maxBackoff  time.Duration
	retention   time.Duration

	counters struct {
		claimed atomic.Int64
		sent    atomic.Int64
		retried atomic.Int64
		dead    atomic.Int64
		skipped atomic.Int64
	}
}

// NewDispatcher wires a queue to providers. providers may be empty: the
// dispatcher then idles instead of sending, keeping rows pending.
func NewDispatcher(queue Queue, providers map[string]Provider, log *slog.Logger) *Dispatcher {
	if log == nil {
		log = slog.Default()
	}
	if providers == nil {
		providers = map[string]Provider{}
	}
	return &Dispatcher{
		queue:       queue,
		providers:   providers,
		log:         log,
		workers:     defaultWorkers,
		batch:       defaultBatch,
		interval:    defaultInterval,
		maxAttempts: defaultMaxAttempts,
		sendTimeout: defaultSendTimeout,
		staleAfter:  defaultStaleAfter,
		baseBackoff: defaultBaseBackoff,
		maxBackoff:  defaultMaxBackoff,
		retention:   defaultRetention,
	}
}

// Configured reports whether at least one provider can send. An unconfigured
// dispatcher is an honest idle state, not an error: notifications are queued
// and stay pending until credentials are provided.
func (d *Dispatcher) Configured() bool {
	for _, p := range d.providers {
		if p != nil {
			return true
		}
	}
	return false
}

// Status lists APNs and FCM with their configured flag, sorted by name.
func (d *Dispatcher) Status() []ProviderStatus {
	names := []string{"apns", "fcm"}
	out := make([]ProviderStatus, 0, len(names))
	for _, name := range names {
		_, ok := d.providers[name]
		out = append(out, ProviderStatus{Name: name, Configured: ok})
	}
	return out
}

// Stats returns cumulative counters since the dispatcher was created.
func (d *Dispatcher) Stats() Stats {
	return Stats{
		Claimed: d.counters.claimed.Load(),
		Sent:    d.counters.sent.Load(),
		Retried: d.counters.retried.Load(),
		Dead:    d.counters.dead.Load(),
		Skipped: d.counters.skipped.Load(),
	}
}

// Run blocks until ctx is cancelled. Without a configured provider it does not
// claim anything: claiming would only burn attempts on rows it cannot send.
func (d *Dispatcher) Run(ctx context.Context) {
	if !d.Configured() {
		d.log.Warn("push dispatcher idle: no provider configured; queued notifications stay pending")
		<-ctx.Done()
		return
	}

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		d.maintenance(ctx)
	}()
	for i := 0; i < d.workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			d.loop(ctx)
		}()
	}
	wg.Wait()
}

func (d *Dispatcher) loop(ctx context.Context) {
	ticker := time.NewTicker(d.interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if _, err := d.DispatchOnce(ctx); err != nil && !errors.Is(err, context.Canceled) {
				d.log.Warn("push dispatch iteration failed", "err", codeOf(err))
			}
		}
	}
}

// maintenance requeues rows stuck in sending (a worker died mid-send) and
// purges finished rows past the retention window.
func (d *Dispatcher) maintenance(ctx context.Context) {
	ticker := time.NewTicker(maintenanceEvery)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if n, err := d.queue.RequeueStale(ctx, d.staleAfter); err != nil {
				if !errors.Is(err, context.Canceled) {
					d.log.Warn("push requeue stale failed", "err", codeOf(err))
				}
			} else if n > 0 {
				d.log.Info("push requeued stale claims", "count", n)
			}
			if purger, ok := d.queue.(Purger); ok {
				if n, err := purger.Purge(ctx, time.Now().Add(-d.retention)); err != nil {
					if !errors.Is(err, context.Canceled) {
						d.log.Warn("push purge failed", "err", codeOf(err))
					}
				} else if n > 0 {
					d.log.Info("push purged finished notifications", "count", n)
				}
			}
		}
	}
}

// DispatchOnce claims one batch and delivers it. It is exported so tests and
// one-shot tools can drive the dispatcher deterministically instead of waiting
// for the ticker.
func (d *Dispatcher) DispatchOnce(ctx context.Context) (Stats, error) {
	var st Stats
	if !d.Configured() {
		return st, ErrNotConfigured
	}
	jobs, err := d.queue.Claim(ctx, d.batch)
	if err != nil {
		return st, err
	}
	for _, job := range jobs {
		d.deliver(ctx, job, &st)
	}
	return st, nil
}

func (d *Dispatcher) deliver(ctx context.Context, job Job, st *Stats) {
	d.counters.claimed.Add(1)
	st.Claimed++

	// A row whose token was deleted (or whose payload violates the privacy
	// allow-list) can never become deliverable. Do not burn retries on it.
	if err := validatePayload(job.Notification); err != nil {
		d.markDead(ctx, job, "payload_rejected", st)
		return
	}
	if job.Token == nil {
		d.markDead(ctx, job, "token_missing", st)
		return
	}
	provider, ok := d.providers[job.Token.Provider]
	if !ok || provider == nil {
		d.log.Debug("push provider not configured; releasing notification",
			"provider", job.Token.Provider, "id", job.ID)
		if err := d.queue.Release(ctx, job.ID, d.baseBackoff); err != nil {
			d.log.Warn("push release failed", "id", job.ID, "err", codeOf(err))
		}
		d.counters.skipped.Add(1)
		st.Skipped++
		return
	}

	sendCtx, cancel := context.WithTimeout(ctx, d.sendTimeout)
	err := provider.Send(sendCtx, job)
	cancel()

	switch {
	case err == nil:
		if err := d.queue.MarkSent(ctx, job.ID); err != nil {
			d.log.Warn("push mark sent failed", "id", job.ID, "err", codeOf(err))
		}
		d.counters.sent.Add(1)
		st.Sent++

	case errors.Is(err, ErrNotConfigured):
		// Honest "I cannot send": keep the row queued, do not consume an attempt.
		if rerr := d.queue.Release(ctx, job.ID, d.baseBackoff); rerr != nil {
			d.log.Warn("push release failed", "id", job.ID, "err", codeOf(rerr))
		}
		d.counters.skipped.Add(1)
		st.Skipped++

	case errors.Is(err, ErrTokenInvalid):
		// The provider said this token is gone. Delete it (only the matching
		// kind: alert vs PushKit) so future events are not queued for it.
		if ierr := d.queue.InvalidateToken(ctx, job.DeviceID, job.Token.VoIP); ierr != nil {
			d.log.Warn("push invalidate token failed", "device", job.DeviceID, "err", codeOf(ierr))
		}
		d.log.Info("push token invalidated by provider",
			"provider", job.Token.Provider, "voip", job.Token.VoIP, "id", job.ID)
		d.markDead(ctx, job, "token_invalid", st)

	case IsPermanent(err):
		d.markDead(ctx, job, codeOf(err), st)

	default:
		code := codeOf(err)
		if job.Attempts >= d.maxAttempts {
			d.markDead(ctx, job, code, st)
			return
		}
		delay := Backoff(job.Attempts, d.baseBackoff, d.maxBackoff)
		if rerr := d.queue.ScheduleRetry(ctx, job.ID, delay, code); rerr != nil {
			d.log.Warn("push schedule retry failed", "id", job.ID, "err", codeOf(rerr))
			return
		}
		d.log.Info("push retry scheduled",
			"id", job.ID, "attempt", job.Attempts, "delay", delay.String(), "code", code)
		d.counters.retried.Add(1)
		st.Retried++
	}
}

func (d *Dispatcher) markDead(ctx context.Context, job Job, code string, st *Stats) {
	if err := d.queue.MarkDead(ctx, job.ID, code); err != nil {
		d.log.Warn("push mark dead failed", "id", job.ID, "err", codeOf(err))
	}
	d.log.Info("push notification dead", "id", job.ID, "kind", string(job.Kind),
		"attempts", job.Attempts, "code", code)
	d.counters.dead.Add(1)
	st.Dead++
}

// Backoff returns the delay before retry number attempt (1-based, matching the
// attempts column after a claim): base, 2*base, 4*base ... capped at max.
// Deterministic on purpose: an operator reading logs can predict the schedule,
// and tests assert exact values. A little jitter is the caller's option via a
// later revision; the queue has per-row next_attempt_at, so a herd is spread by
// claim ordering anyway.
func Backoff(attempt int, base, max time.Duration) time.Duration {
	if base <= 0 {
		base = defaultBaseBackoff
	}
	if max <= 0 {
		max = defaultMaxBackoff
	}
	if max < base {
		max = base
	}
	if attempt < 1 {
		attempt = 1
	}
	// Cap the shift: beyond 62 the multiplication would overflow.
	if attempt > 62 {
		return max
	}
	delay := base
	for i := 1; i < attempt; i++ {
		delay *= 2
		if delay >= max {
			return max
		}
	}
	if delay > max {
		return max
	}
	return delay
}

// sortedProviderNames is used by tests and diagnostics.
func sortedProviderNames(providers map[string]Provider) []string {
	names := make([]string, 0, len(providers))
	for name := range providers {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}
