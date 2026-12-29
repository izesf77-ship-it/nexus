package mvp

import (
	"context"
	"fmt"
	"log/slog"
	"time"
)

// RunMaintenance removes rows that have no further use: spent counters, expired
// intents and challenges, old tickets. Without it the counter table grows by
// one row per subject per window forever, and expired intents keep addresses
// and public keys around long after they stopped meaning anything.
//
// It runs hourly. Each statement is bounded and indexed; none of them scan a
// growing table without a time predicate.
func (s *Server) RunMaintenance(ctx context.Context) {
	s.cleanup(ctx)
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	expiry := time.NewTicker(15 * time.Second)
	defer expiry.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-expiry.C:
			for i := 0; i < 250; i++ {
				ok, err := s.expireNext(ctx)
				if err != nil {
					slog.Warn("message expiry batch interrupted")
				}
				if err != nil || !ok {
					break
				}
			}
		case <-ticker.C:
			s.cleanup(ctx)
		}
	}
}

func (s *Server) cleanup(ctx context.Context) {
	statements := []struct {
		name string
		sql  string
	}{
		{"usage counters", `DELETE FROM usage_counters WHERE window_start < now() - interval '48 hours'`},
		{"registration intents", `DELETE FROM registration_intents
			WHERE (consumed_at IS NOT NULL AND consumed_at < now() - interval '1 hour')
			   OR (consumed_at IS NULL AND expires_at < now() - interval '24 hours')`},
		{"email changes", `DELETE FROM email_changes
			WHERE (consumed_at IS NOT NULL AND consumed_at < now() - interval '1 hour')
			   OR (consumed_at IS NULL AND expires_at < now() - interval '24 hours')`},
		{"attestation challenges", `DELETE FROM attestation_challenges
			WHERE expires_at < now() - interval '1 hour'`},
		{"recovery tickets", `DELETE FROM recovery_tickets
			WHERE expires_at < now() - interval '1 hour'`},
	}
	for _, stmt := range statements {
		if _, err := s.pool.Exec(ctx, stmt.sql); err != nil {
			slog.Warn("maintenance failed", "task", stmt.name, "err", err.Error())
		}
	}
	s.cleanupUploads(ctx)
}

// cleanupUploads removes the bytes of uploads that will never be completed:
// abandoned chunk sets and uploads a client explicitly aborted. Rows stay (the
// attachment table references them) but the storage is freed.
func (s *Server) cleanupUploads(ctx context.Context) {
	if s.blobs == nil {
		return
	}
	rows, err := s.pool.Query(ctx, `
		SELECT id, total_chunks, status FROM uploads
		WHERE (status IN ('open', 'assembling') AND created_at < now() - interval '24 hours')
		   OR (status = 'aborted' AND created_at < now() - interval '1 hour')
		ORDER BY created_at
		LIMIT 200`)
	if err != nil {
		slog.Warn("maintenance failed", "task", "stale uploads", "err", err.Error())
		return
	}
	type stale struct {
		id     string
		total  int
		status string
	}
	var items []stale
	for rows.Next() {
		var item stale
		if err := rows.Scan(&item.id, &item.total, &item.status); err != nil {
			rows.Close()
			slog.Warn("maintenance failed", "task", "stale uploads", "err", err.Error())
			return
		}
		items = append(items, item)
	}
	rows.Close()
	for _, item := range items {
		for i := 1; i <= item.total; i++ {
			_ = s.blobs.Delete(ctx, fmt.Sprintf("uploads/%s/%d", item.id, i))
		}
		if item.status == "aborted" {
			// Nothing references an aborted upload, so the row can go too;
			// otherwise every hourly pass would find it again forever.
			if _, err := s.pool.Exec(ctx, `
				DELETE FROM uploads WHERE id = $1 AND status = 'aborted'
				AND NOT EXISTS (SELECT 1 FROM attachments WHERE upload_id = $1)`, item.id); err != nil {
				slog.Warn("maintenance failed", "task", "stale upload row", "err", err.Error())
			}
			continue
		}
		if _, err := s.pool.Exec(ctx, `
			UPDATE uploads SET status = 'aborted'
			WHERE id = $1 AND status IN ('open', 'assembling')`, item.id); err != nil {
			slog.Warn("maintenance failed", "task", "stale upload row", "err", err.Error())
		}
	}
	if len(items) > 0 {
		slog.Info("maintenance removed stale uploads", "count", len(items))
	}
}
