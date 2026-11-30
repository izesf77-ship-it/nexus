package delivery

import (
	"context"
	"errors"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"
)

// Dispatcher pushes pending outbox rows to live connections. Offline devices
// keep their rows; they are recovered through Sync, never dropped.
type Dispatcher struct {
	store       *Store
	hub         *Hub
	log         *slog.Logger
	workerID    string
	workers     int
	batch       int
	interval    time.Duration
	lease       time.Duration
	maxAttempts int

	stats struct {
		claimed   atomic.Int64
		delivered atomic.Int64
		retried   atomic.Int64
	}
}

func NewDispatcher(store *Store, hub *Hub, log *slog.Logger) *Dispatcher {
	return &Dispatcher{
		store:       store,
		hub:         hub,
		log:         log,
		workerID:    "worker-" + NewULID()[20:],
		workers:     2,
		batch:       100,
		interval:    50 * time.Millisecond,
		lease:       30 * time.Second,
		maxAttempts: 10,
	}
}

// WithInterval is used by tests to speed the loop up.
func (d *Dispatcher) WithInterval(v time.Duration) *Dispatcher { d.interval = v; return d }

func (d *Dispatcher) WithWorkers(n int) *Dispatcher {
	if n > 0 {
		d.workers = n
	}
	return d
}

// Run blocks until ctx is cancelled.
func (d *Dispatcher) Run(ctx context.Context) {
	go func() {
		t := time.NewTicker(2 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				c, del, ret := d.Stats()
				d.log.Info("dispatcher stats", "claimed", c, "delivered", del, "retried", ret)
			}
		}
	}()
	var wg sync.WaitGroup
	for i := 0; i < d.workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ticker := time.NewTicker(d.interval)
			defer ticker.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-ticker.C:
					if _, err := d.DispatchOnce(ctx); err != nil && !errors.Is(err, context.Canceled) {
						d.log.Warn("dispatch", "err", err)
					}
				}
			}
		}()
	}
	wg.Wait()
}

// DispatchOnce claims a batch and pushes it. Exported so tests can drive the
// dispatcher deterministically instead of waiting for the ticker.
func (d *Dispatcher) DispatchOnce(ctx context.Context) (int, error) {
	claimed, err := d.store.Claim(ctx, d.workerID, d.batch, int(d.lease.Seconds()))
	if err != nil {
		return 0, err
	}
	d.stats.claimed.Add(int64(len(claimed)))

	delivered := 0
	for _, c := range claimed {
		if err := d.hub.Send(ctx, c.DeviceID, c.Envelope); err != nil {
			d.log.Warn("delivery attempt failed", "device", c.DeviceID, "seq", c.Seq, "attempt", c.Attempts, "err", err)
			delay := backoff(c.Attempts)
			if err := d.store.ScheduleRetry(ctx, c.DeviceID, c.Seq, c.Attempts, d.maxAttempts, int(delay.Milliseconds())); err != nil {
				d.log.Warn("schedule retry", "device", c.DeviceID, "seq", c.Seq, "err", err)
			}
			d.stats.retried.Add(1)
			continue
		}
		if err := d.store.MarkDelivered(ctx, c.DeviceID, c.Seq); err != nil {
			d.log.Warn("mark delivered", "device", c.DeviceID, "seq", c.Seq, "err", err)
			continue
		}
		delivered++
		d.stats.delivered.Add(1)
	}
	return delivered, nil
}

// Stats returns a snapshot for reports and tests.
func (d *Dispatcher) Stats() (claimed, delivered, retried int64) {
	return d.stats.claimed.Load(), d.stats.delivered.Load(), d.stats.retried.Load()
}

// backoff is exponential with a cap; attempt 0 -> 100ms, 1 -> 200ms ... 30s.
func backoff(attempts int) time.Duration {
	if attempts > 8 {
		attempts = 8
	}
	d := 100 * time.Millisecond * time.Duration(1<<attempts)
	if d > 30*time.Second {
		return 30 * time.Second
	}
	return d
}
