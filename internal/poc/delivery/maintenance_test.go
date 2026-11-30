package delivery

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func testMaintenance() *Maintenance {
	cfg := DefaultMaintenanceConfig()
	cfg.AckedRetention = 7 * 24 * time.Hour
	cfg.BatchSize = 10
	cfg.MaxBatches = 20
	cfg.MaxPendingPerDev = 10
	cfg.StuckAfter = 10 * time.Minute
	return NewMaintenance(nil, cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
}

func TestGCDeletesOnlyOldAcknowledgedRows(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	for i := 1; i <= 4; i++ {
		h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("gc-%d", i), "x")
	}
	// Ack 1..3, then backdate #1 beyond retention.
	claims := Claims{UserID: bob.UserID, DeviceID: bob.DeviceID}
	if err := h.engine.Ack(context.Background(), claims, 3); err != nil {
		t.Fatalf("ack: %v", err)
	}
	if _, err := h.pool.Exec(context.Background(), `
		UPDATE device_outbox SET acked_at = now() - interval '8 days'
		WHERE device_id=$1 AND seq=1`, bob.DeviceID); err != nil {
		t.Fatalf("backdate: %v", err)
	}

	m := testMaintenance()
	m.store = h.store
	report, err := m.RunOnce(context.Background())
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if report.Deleted != 1 {
		t.Fatalf("deleted = %d, want 1", report.Deleted)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1`, bob.DeviceID); n != 3 {
		t.Fatalf("rows left = %d, want 3 (unacked must never be deleted)", n)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND acked_at IS NULL`, bob.DeviceID); n != 1 {
		t.Fatalf("unacked rows = %d, want 1", n)
	}
}

func TestGCIsBatched(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	for i := 1; i <= 5; i++ {
		h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("batch-%d", i), "x")
	}
	claims := Claims{UserID: bob.UserID, DeviceID: bob.DeviceID}
	if err := h.engine.Ack(context.Background(), claims, 5); err != nil {
		t.Fatalf("ack: %v", err)
	}
	if _, err := h.pool.Exec(context.Background(), `
		UPDATE device_outbox SET acked_at = now() - interval '30 days' WHERE device_id=$1`, bob.DeviceID); err != nil {
		t.Fatalf("backdate: %v", err)
	}

	m := testMaintenance()
	m.store = h.store
	m.cfg.BatchSize = 2
	report, err := m.RunOnce(context.Background())
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if report.Deleted != 5 {
		t.Fatalf("deleted = %d, want 5", report.Deleted)
	}
	if report.Batches < 3 {
		t.Fatalf("batches = %d, want >= 3", report.Batches)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox`); n != 0 {
		t.Fatalf("rows left = %d", n)
	}
}

func TestBacklogIsReportedButNotDeleted(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	for i := 1; i <= 12; i++ {
		h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("backlog-%d", i), "x")
	}
	m := testMaintenance()
	m.store = h.store
	m.cfg.MaxPendingPerDev = 10
	report, err := m.RunOnce(context.Background())
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if report.Deleted != 0 {
		t.Fatalf("deleted = %d, unacked rows must never be deleted", report.Deleted)
	}
	if len(report.BackloggedDevices) != 1 || report.BackloggedDevices[0].DeviceID != bob.DeviceID {
		t.Fatalf("backlog = %+v", report.BackloggedDevices)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE acked_at IS NULL`); n != 12 {
		t.Fatalf("rows = %d, want 12", n)
	}
}

func TestStuckHeadIsReported(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	for i := 1; i <= 3; i++ {
		h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("stuck-%d", i), "x")
	}
	if _, err := h.pool.Exec(context.Background(), `
		UPDATE device_outbox
		SET attempts = 10, next_attempt_at = now() - interval '1 hour'
		WHERE device_id=$1 AND seq=1`, bob.DeviceID); err != nil {
		t.Fatalf("park head: %v", err)
	}
	m := testMaintenance()
	m.store = h.store
	report, err := m.RunOnce(context.Background())
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if len(report.StuckHeads) != 1 {
		t.Fatalf("stuck = %+v, want 1", report.StuckHeads)
	}
	if report.StuckHeads[0].Seq != 1 || report.StuckHeads[0].Attempts != 10 {
		t.Fatalf("stuck head = %+v", report.StuckHeads[0])
	}
}

func TestOutboxMetricsEndpoint(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	h.send(alice.Token, alice.DeviceID, chatID, "metrics-1", "x")
	h.api.WithDispatcher(NewDispatcher(h.store, h.hub, slog.Default()))

	req := httptest.NewRequest(http.MethodGet, "/poc/v1/dev/metrics", nil)
	rec := httptest.NewRecorder()
	h.api.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	body := rec.Body.String()
	for _, want := range []string{
		`nexus_outbox_rows{state="pending"} 1`,
		"nexus_outbox_oldest_pending_seconds",
		"nexus_dispatcher_claimed_total",
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("metrics missing %q:\n%s", want, body)
		}
	}
	_ = bob
}

func TestDeviceDiagnosticsEndpoint(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	for i := 1; i <= 2; i++ {
		h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("diag-%d", i), "x")
	}
	req := httptest.NewRequest(http.MethodGet, "/poc/v1/dev/outbox/"+bob.DeviceID, nil)
	rec := httptest.NewRecorder()
	h.api.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d body=%s", rec.Code, rec.Body.String())
	}
	var diag DeviceDiagnostics
	if err := json.Unmarshal(rec.Body.Bytes(), &diag); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if diag.Pending != 2 || diag.HeadSeq == nil || *diag.HeadSeq != 1 {
		t.Fatalf("diag = %+v", diag)
	}
}
