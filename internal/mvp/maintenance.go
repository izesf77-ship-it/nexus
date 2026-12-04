package mvp

import (
	"context"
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
	for {
		select {
		case <-ctx.Done():
			return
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
}
