package delivery

import (
	"context"
	"fmt"
	"log/slog"
	"testing"
	"time"
)

// Regression for the head-of-line bug found by the load test: a backed-off
// event must block its device's later events instead of being skipped, because
// skipping reorders the stream and hub.Send would drop the late event.
func TestBackoffDoesNotSkipHeadOfLine(t *testing.T) {
	h := newHarness(t)
	alice, bob, chatID := h.seedChat()

	for i := 1; i <= 5; i++ {
		if status, _ := h.send(alice.Token, alice.DeviceID, chatID, fmt.Sprintf("hol-%d", i), "x"); status != 201 {
			t.Fatalf("send %d status = %d", i, status)
		}
	}

	d := NewDispatcher(h.store, h.hub, slog.Default())
	// Bob is offline: the dispatcher claims seq 1, fails and backs it off.
	if _, err := d.DispatchOnce(context.Background()); err != nil {
		t.Fatalf("dispatch: %v", err)
	}
	if n := h.count(`SELECT count(*) FROM device_outbox WHERE device_id=$1 AND delivered_at IS NOT NULL`, bob.DeviceID); n != 0 {
		t.Fatalf("delivered %d events while head was offline, want 0", n)
	}
	var attempts int
	if err := h.pool.QueryRow(context.Background(),
		`SELECT attempts FROM device_outbox WHERE device_id=$1 AND seq=1`, bob.DeviceID).Scan(&attempts); err != nil {
		t.Fatalf("attempts: %v", err)
	}
	if attempts != 1 {
		t.Fatalf("attempts = %d, want 1", attempts)
	}

	// Once Bob connects, events must arrive in order 1..5; seq 2..5 must not
	// overtake the backed-off seq 1.
	ws := h.dial(bob.Token, bob.DeviceID, 0)
	h.drain(d, bob.DeviceID)
	for want := int64(1); want <= 5; want++ {
		ev, ok := ws.next(3 * time.Second)
		if !ok || ev.Seq != want {
			t.Fatalf("event seq = %d ok=%v, want %d", ev.Seq, ok, want)
		}
	}
}
