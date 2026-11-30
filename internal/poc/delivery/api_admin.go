package delivery

import (
	"fmt"
	"net/http"
)

// handleMetrics exposes Prometheus text format. It is dev/admin-only: the
// production surface will live on the internal admin listener, not on the
// public API host.
func (a *API) handleMetrics(w http.ResponseWriter, r *http.Request) {
	if !a.devMode {
		writeProblem(w, http.StatusNotFound, "not_found", "metrics disabled")
		return
	}
	stats, err := a.store.OutboxStats(r.Context())
	if err != nil {
		writeProblem(w, http.StatusInternalServerError, "internal", err.Error())
		return
	}
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")

	fmt.Fprintln(w, "# HELP nexus_outbox_rows Rows in device_outbox by state.")
	fmt.Fprintln(w, "# TYPE nexus_outbox_rows gauge")
	fmt.Fprintf(w, "nexus_outbox_rows{state=\"pending\"} %d\n", stats.Pending)
	fmt.Fprintf(w, "nexus_outbox_rows{state=\"delivered_unacked\"} %d\n", stats.DeliveredUnacked)
	fmt.Fprintf(w, "nexus_outbox_rows{state=\"acked\"} %d\n", stats.Acked)
	fmt.Fprintln(w, "# HELP nexus_outbox_oldest_pending_seconds Age of the oldest unacknowledged event.")
	fmt.Fprintln(w, "# TYPE nexus_outbox_oldest_pending_seconds gauge")
	fmt.Fprintf(w, "nexus_outbox_oldest_pending_seconds %.3f\n", stats.OldestPendingAge.Seconds())
	fmt.Fprintln(w, "# HELP nexus_outbox_max_device_backlog Largest per-device unacked queue.")
	fmt.Fprintln(w, "# TYPE nexus_outbox_max_device_backlog gauge")
	fmt.Fprintf(w, "nexus_outbox_max_device_backlog %d\n", stats.MaxDeviceBacklog)

	if a.dispatcher != nil {
		claimed, delivered, retried := a.dispatcher.Stats()
		fmt.Fprintln(w, "# HELP nexus_dispatcher_claimed_total Events claimed by the dispatcher.")
		fmt.Fprintln(w, "# TYPE nexus_dispatcher_claimed_total counter")
		fmt.Fprintf(w, "nexus_dispatcher_claimed_total %d\n", claimed)
		fmt.Fprintln(w, "# HELP nexus_dispatcher_delivered_total Events written to a live connection.")
		fmt.Fprintln(w, "# TYPE nexus_dispatcher_delivered_total counter")
		fmt.Fprintf(w, "nexus_dispatcher_delivered_total %d\n", delivered)
		fmt.Fprintln(w, "# HELP nexus_dispatcher_retried_total Delivery attempts that failed and were rescheduled.")
		fmt.Fprintln(w, "# TYPE nexus_dispatcher_retried_total counter")
		fmt.Fprintf(w, "nexus_dispatcher_retried_total %d\n", retried)
	}
}

func (a *API) handleOutboxDiag(w http.ResponseWriter, r *http.Request) {
	if !a.devMode {
		writeProblem(w, http.StatusNotFound, "not_found", "diagnostics disabled")
		return
	}
	deviceID := r.PathValue("device_id")
	diag, err := a.store.DeviceDiagnostics(r.Context(), deviceID)
	if err != nil {
		writeProblem(w, http.StatusNotFound, "not_found", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, diag)
}

func (a *API) handleMaintenance(w http.ResponseWriter, r *http.Request) {
	if !a.devMode || a.maintenance == nil {
		writeProblem(w, http.StatusNotFound, "not_found", "maintenance disabled")
		return
	}
	report, err := a.maintenance.RunOnce(r.Context())
	if err != nil {
		writeProblem(w, http.StatusInternalServerError, "internal", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, report)
}
