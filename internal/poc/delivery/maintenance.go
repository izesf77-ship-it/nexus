package delivery

import (
	"context"
	"fmt"
	"log/slog"
	"time"
)

// MaintenanceConfig controls safe outbox housekeeping.
//
// Retention rules (docs/stage3/OUTBOX_MAINTENANCE.md):
//   - only rows with acked_at != NULL may ever be deleted;
//   - unacknowledged rows are never deleted, no matter how old or how large
//     the backlog, because they are the only copy for that device;
//   - backlog and stuck heads are reported, not silently dropped.
type MaintenanceConfig struct {
	AckedRetention   time.Duration // default 7 days
	BatchSize        int           // rows per DELETE statement
	MaxBatches       int           // bound per RunOnce call
	MaxPendingPerDev int           // backlog alert threshold
	StuckAfter       time.Duration // head with attempts >= MaxAttempts
	MaxAttempts      int
}

func DefaultMaintenanceConfig() MaintenanceConfig {
	return MaintenanceConfig{
		AckedRetention:   7 * 24 * time.Hour,
		BatchSize:        1000,
		MaxBatches:       20,
		MaxPendingPerDev: 10000,
		StuckAfter:       10 * time.Minute,
		MaxAttempts:      10,
	}
}

type Maintenance struct {
	store *Store
	cfg   MaintenanceConfig
	log   *slog.Logger
	now   func() time.Time
}

func NewMaintenance(store *Store, cfg MaintenanceConfig, log *slog.Logger) *Maintenance {
	return &Maintenance{store: store, cfg: cfg, log: log, now: time.Now}
}

type BacklogDevice struct {
	DeviceID string `json:"device_id"`
	Pending  int64  `json:"pending"`
}

type StuckHead struct {
	DeviceID   string `json:"device_id"`
	Seq        int64  `json:"seq"`
	Attempts   int    `json:"attempts"`
	OverdueSec int64  `json:"overdue_seconds"`
}

type MaintenanceReport struct {
	Deleted           int             `json:"deleted"`
	Batches           int             `json:"batches"`
	StuckHeads        []StuckHead     `json:"stuck_heads"`
	BackloggedDevices []BacklogDevice `json:"backlogged_devices"`
	PendingTotal      int64           `json:"pending_total"`
	OldestPendingAge  int64           `json:"oldest_pending_seconds"`
	MaxDeviceBacklog  int64           `json:"max_device_backlog"`
	RunAt             time.Time       `json:"run_at"`
}

// RunOnce performs one bounded maintenance pass.
func (m *Maintenance) RunOnce(ctx context.Context) (MaintenanceReport, error) {
	report := MaintenanceReport{RunAt: m.now()}
	cutoff := m.now().Add(-m.cfg.AckedRetention)

	for i := 0; i < m.cfg.MaxBatches; i++ {
		deleted, err := m.store.DeleteAckedBefore(ctx, cutoff, m.cfg.BatchSize)
		if err != nil {
			return report, fmt.Errorf("delete acked batch: %w", err)
		}
		report.Deleted += deleted
		report.Batches++
		if deleted < m.cfg.BatchSize {
			break
		}
	}

	stats, err := m.store.OutboxStats(ctx)
	if err != nil {
		return report, fmt.Errorf("outbox stats: %w", err)
	}
	report.PendingTotal = stats.Pending
	report.OldestPendingAge = int64(stats.OldestPendingAge.Seconds())
	report.MaxDeviceBacklog = stats.MaxDeviceBacklog

	backlog, err := m.store.BacklogDevices(ctx, m.cfg.MaxPendingPerDev, 50)
	if err != nil {
		return report, fmt.Errorf("backlog: %w", err)
	}
	report.BackloggedDevices = backlog

	stuck, err := m.store.StuckHeads(ctx, m.cfg.MaxAttempts, m.cfg.StuckAfter, 50)
	if err != nil {
		return report, fmt.Errorf("stuck heads: %w", err)
	}
	report.StuckHeads = stuck

	if len(stuck) > 0 || len(backlog) > 0 {
		m.log.Warn("outbox maintenance found problems",
			"stuck_heads", len(stuck), "backlogged_devices", len(backlog), "pending", stats.Pending)
	}
	return report, nil
}

// Run executes RunOnce every interval until ctx is cancelled.
func (m *Maintenance) Run(ctx context.Context, interval time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if _, err := m.RunOnce(ctx); err != nil {
				m.log.Error("outbox maintenance", "err", err)
			}
		}
	}
}
