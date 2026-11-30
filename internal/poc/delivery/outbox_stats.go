package delivery

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
)

// OutboxStats is a point-in-time view used by metrics and maintenance.
type OutboxStats struct {
	Total            int64
	Pending          int64 // never delivered
	DeliveredUnacked int64 // written to a socket, not acknowledged
	Acked            int64
	OldestPendingAge time.Duration
	MaxDeviceBacklog int64
}

func (s *Store) OutboxStats(ctx context.Context) (OutboxStats, error) {
	var st OutboxStats
	var oldestSeconds float64
	err := s.pool.QueryRow(ctx, `
		SELECT
			count(*),
			count(*) FILTER (WHERE acked_at IS NULL AND delivered_at IS NULL),
			count(*) FILTER (WHERE acked_at IS NULL AND delivered_at IS NOT NULL),
			count(*) FILTER (WHERE acked_at IS NOT NULL),
			coalesce(max(extract(epoch FROM (now() - created_at)))
				FILTER (WHERE acked_at IS NULL), 0)::float8
		FROM device_outbox`).Scan(
		&st.Total, &st.Pending, &st.DeliveredUnacked, &st.Acked, &oldestSeconds)
	if err != nil {
		return st, err
	}
	st.OldestPendingAge = time.Duration(oldestSeconds * float64(time.Second))
	if err := s.pool.QueryRow(ctx, `
		SELECT coalesce(max(c), 0) FROM (
			SELECT count(*) AS c FROM device_outbox
			WHERE acked_at IS NULL GROUP BY device_id
		) per_device`).Scan(&st.MaxDeviceBacklog); err != nil {
		return st, err
	}
	return st, nil
}

// DeleteAckedBefore removes at most limit acknowledged rows. It can never
// touch an unacknowledged row: the predicate is part of the DELETE itself.
func (s *Store) DeleteAckedBefore(ctx context.Context, cutoff time.Time, limit int) (int, error) {
	if limit <= 0 {
		return 0, nil
	}
	tag, err := s.pool.Exec(ctx, `
		DELETE FROM device_outbox
		WHERE ctid IN (
			SELECT ctid FROM device_outbox
			WHERE acked_at IS NOT NULL AND acked_at < $1
			ORDER BY acked_at
			LIMIT $2
		)`, cutoff, limit)
	if err != nil {
		return 0, err
	}
	return int(tag.RowsAffected()), nil
}

func (s *Store) BacklogDevices(ctx context.Context, threshold int, limit int) ([]BacklogDevice, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT device_id, count(*) AS pending
		FROM device_outbox
		WHERE acked_at IS NULL
		GROUP BY device_id
		HAVING count(*) > $1
		ORDER BY pending DESC
		LIMIT $2`, threshold, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []BacklogDevice
	for rows.Next() {
		var d BacklogDevice
		if err := rows.Scan(&d.DeviceID, &d.Pending); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// StuckHeads reports devices whose oldest unacked event is parked after the
// retry budget or has been overdue for a long time.
func (s *Store) StuckHeads(ctx context.Context, maxAttempts int, overdue time.Duration, limit int) ([]StuckHead, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT o.device_id, o.seq, o.attempts,
		       greatest(0, extract(epoch FROM (now() - o.next_attempt_at)))::bigint
		FROM device_outbox o
		WHERE o.acked_at IS NULL
		  AND o.attempts >= $1
		  AND o.seq = (
		      SELECT min(seq) FROM device_outbox
		      WHERE device_id = o.device_id AND acked_at IS NULL
		  )
		  AND o.next_attempt_at < now() - make_interval(secs => $2)
		ORDER BY o.next_attempt_at
		LIMIT $3`, maxAttempts, int(overdue.Seconds()), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []StuckHead
	for rows.Next() {
		var h StuckHead
		if err := rows.Scan(&h.DeviceID, &h.Seq, &h.Attempts, &h.OverdueSec); err != nil {
			return nil, err
		}
		out = append(out, h)
	}
	return out, rows.Err()
}

// DeviceDiagnostics is the admin view of one device's queue.
type DeviceDiagnostics struct {
	DeviceID       string     `json:"device_id"`
	HeadSeq        *int64     `json:"head_seq"`
	HeadAgeSeconds float64    `json:"head_age_seconds"`
	HeadAttempts   int        `json:"head_attempts"`
	Pending        int64      `json:"pending"`
	Acked          int64      `json:"acked"`
	LastAckedSeq   int64      `json:"last_acked_seq"`
	LastActivity   *time.Time `json:"last_seen_at"`
}

func (s *Store) DeviceDiagnostics(ctx context.Context, deviceID string) (DeviceDiagnostics, error) {
	var d DeviceDiagnostics
	d.DeviceID = deviceID
	if err := s.pool.QueryRow(ctx, `
		SELECT coalesce(last_acked_seq, 0), last_seen_at FROM devices WHERE id = $1`, deviceID).
		Scan(&d.LastAckedSeq, &d.LastActivity); err != nil {
		return d, fmt.Errorf("device: %w", err)
	}
	if err := s.pool.QueryRow(ctx, `
		SELECT count(*) FILTER (WHERE acked_at IS NULL),
		       count(*) FILTER (WHERE acked_at IS NOT NULL)
		FROM device_outbox WHERE device_id = $1`, deviceID).
		Scan(&d.Pending, &d.Acked); err != nil {
		return d, err
	}
	var seq int64
	var age float64
	var attempts int
	err := s.pool.QueryRow(ctx, `
		SELECT seq, extract(epoch FROM (now() - created_at)), attempts
		FROM device_outbox
		WHERE device_id = $1 AND acked_at IS NULL
		ORDER BY seq LIMIT 1`, deviceID).Scan(&seq, &age, &attempts)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return d, err
	}
	if err == nil {
		d.HeadSeq = &seq
		d.HeadAgeSeconds = age
		d.HeadAttempts = attempts
	}
	return d, nil
}
