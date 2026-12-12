package push

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// querier is satisfied by *pgxpool.Pool and pgx.Tx, so the same helpers can be
// used inside a caller's transaction later.
type querier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
}

// Queue is the persistence surface the dispatcher needs. *Store implements it
// over PostgreSQL; tests substitute an in-memory fake.
type Queue interface {
	// Enqueue inserts one notification. created is false when the idempotency
	// key already existed, which makes re-delivery of the same event a no-op.
	Enqueue(ctx context.Context, n Notification) (id int64, created bool, err error)
	// Claim takes up to limit due rows, locks them with FOR UPDATE SKIP LOCKED
	// and increments attempts. Rows whose device has a token carry it.
	Claim(ctx context.Context, limit int) ([]Job, error)
	MarkSent(ctx context.Context, id int64) error
	// ScheduleRetry sets status failed and the next attempt time.
	ScheduleRetry(ctx context.Context, id int64, delay time.Duration, code string) error
	// MarkDead gives up on a row: no further attempt will be made.
	MarkDead(ctx context.Context, id int64, code string) error
	// Release returns a claimed row to pending without consuming an attempt.
	// Used when no provider is configured: it must not look like a failure.
	Release(ctx context.Context, id int64, delay time.Duration) error
	// InvalidateToken deletes a device token the provider rejected. voip says
	// which table holds it: alert (push_tokens) or PushKit (push_voip_tokens).
	InvalidateToken(ctx context.Context, deviceID string, voip bool) error
	// RequeueStale returns rows stuck in sending (worker crash) to pending.
	RequeueStale(ctx context.Context, olderThan time.Duration) (int64, error)
}

// Store is the PostgreSQL implementation of Queue.
type Store struct {
	pool *pgxpool.Pool
}

// NewStore wraps a pool. The zero value is not usable.
func NewStore(pool *pgxpool.Pool) *Store { return &Store{pool: pool} }

// Pool exposes the underlying pool for callers that need to embed queue writes
// in a wider transaction.
func (s *Store) Pool() *pgxpool.Pool { return s.pool }

// Enqueue writes one notification and returns its id. A duplicate idempotency
// key is not an error: created is false and the existing id is returned, so a
// retried HTTP request or a replayed event cannot produce a second buzz.
func (s *Store) Enqueue(ctx context.Context, n Notification) (int64, bool, error) {
	return s.enqueue(ctx, s.pool, n)
}

// EnqueueTx is Enqueue inside the caller's transaction. API code that creates
// the event and its notification atomically can use it; the queue row then
// commits or rolls back with the event.
func (s *Store) EnqueueTx(ctx context.Context, tx pgx.Tx, n Notification) (int64, bool, error) {
	return s.enqueue(ctx, tx, n)
}

func (s *Store) enqueue(ctx context.Context, q querier, n Notification) (int64, bool, error) {
	if err := n.Validate(); err != nil {
		return 0, false, err
	}
	key := n.Key()
	payload, err := json.Marshal(n.Payload())
	if err != nil {
		return 0, false, err
	}

	var id int64
	err = q.QueryRow(ctx, `
		INSERT INTO push_notifications
			(user_id, device_id, kind, chat_id, message_id, call_id, payload, idempotency_key)
		VALUES ($1, $2, $3, NULLIF($4, ''), NULLIF($5, ''), NULLIF($6, ''), $7::jsonb, $8)
		ON CONFLICT (idempotency_key) DO NOTHING
		RETURNING id`,
		n.UserID, n.DeviceID, string(n.Kind), n.ChatID, n.MessageID, n.CallID, payload, key).Scan(&id)
	if err == nil {
		return id, true, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return 0, false, err
	}
	// Conflict: the event was already queued for this device.
	if err := q.QueryRow(ctx, `
		SELECT id FROM push_notifications WHERE idempotency_key = $1`, key).Scan(&id); err != nil {
		return 0, false, err
	}
	return id, false, nil
}

// Claim takes up to limit due notifications. The CTE locks candidates with
// FOR UPDATE SKIP LOCKED so concurrent workers never claim the same row, then
// the UPDATE marks them sending and bumps attempts. The final SELECT joins the
// device token: a notification whose token was deleted between enqueue and
// claim simply comes back with Token == nil and is marked dead by the worker.
//
// kind = 'call' prefers the device's PushKit token (rapid wake, CallKit) and
// falls back to the alert token. Missed calls and messages use the alert token,
// because they are shown as ordinary notifications.
func (s *Store) Claim(ctx context.Context, limit int) ([]Job, error) {
	if limit <= 0 {
		limit = 50
	}
	rows, err := s.pool.Query(ctx, `
		WITH candidate AS (
			SELECT id
			FROM push_notifications
			WHERE status IN ('pending', 'failed') AND next_attempt_at <= now()
			ORDER BY next_attempt_at, id
			LIMIT $1
			FOR UPDATE SKIP LOCKED
		), claimed AS (
			UPDATE push_notifications p
			SET status = 'sending', claimed_at = now(), attempts = p.attempts + 1
			FROM candidate c
			WHERE p.id = c.id
			RETURNING p.id, p.user_id, p.device_id, p.kind, p.chat_id,
			          p.message_id, p.call_id, p.idempotency_key, p.attempts, p.created_at
		)
		SELECT c.id, c.user_id, c.device_id, c.kind, c.chat_id, c.message_id,
		       c.call_id, c.idempotency_key, c.attempts, c.created_at,
		       CASE WHEN c.kind = 'call' AND v.token IS NOT NULL THEN v.provider
		            ELSE t.provider END AS provider,
		       CASE WHEN c.kind = 'call' AND v.token IS NOT NULL THEN v.token
		            ELSE t.token END AS token,
		       CASE WHEN c.kind = 'call' AND v.token IS NOT NULL THEN v.environment
		            ELSE t.environment END AS environment,
		       (c.kind = 'call' AND v.token IS NOT NULL) AS voip
		FROM claimed c
		LEFT JOIN push_tokens t ON t.device_id = c.device_id
		LEFT JOIN push_voip_tokens v ON v.device_id = c.device_id
		ORDER BY c.id`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var jobs []Job
	for rows.Next() {
		var (
			j                            Job
			chatID, messageID, callID    *string
			kind                         string
			provider, token, environment *string
			voip                         bool
			createdAt                    time.Time
		)
		if err := rows.Scan(
			&j.ID, &j.UserID, &j.DeviceID, &kind, &chatID, &messageID,
			&callID, &j.IdempotencyKey, &j.Attempts, &createdAt,
			&provider, &token, &environment, &voip,
		); err != nil {
			return nil, err
		}
		j.Kind = Kind(kind)
		j.ChatID = deref(chatID)
		j.MessageID = deref(messageID)
		j.CallID = deref(callID)
		j.CreatedAt = createdAt
		if provider != nil && token != nil && *provider != "" && *token != "" {
			j.Token = &Token{
				Provider:    *provider,
				Value:       *token,
				Environment: deref(environment),
				VoIP:        voip,
			}
		}
		jobs = append(jobs, j)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return jobs, nil
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

// MarkSent records a successful delivery.
func (s *Store) MarkSent(ctx context.Context, id int64) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE push_notifications
		SET status = 'sent', sent_at = now(), claimed_at = NULL, last_error = NULL
		WHERE id = $1 AND status = 'sending'`, id)
	return err
}

// ScheduleRetry keeps the row in the queue with exponential backoff.
func (s *Store) ScheduleRetry(ctx context.Context, id int64, delay time.Duration, code string) error {
	next := time.Now().UTC().Add(delay)
	_, err := s.pool.Exec(ctx, `
		UPDATE push_notifications
		SET status = 'failed', next_attempt_at = $2, claimed_at = NULL, last_error = $3
		WHERE id = $1 AND status = 'sending'`, id, next, truncateCode(code))
	return err
}

// MarkDead gives up: the row will never be attempted again. The row is kept so
// an operator can see why (last_error), and for retention cleanup.
func (s *Store) MarkDead(ctx context.Context, id int64, code string) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE push_notifications
		SET status = 'dead', claimed_at = NULL, last_error = $2
		WHERE id = $1 AND status = 'sending'`, id, truncateCode(code))
	return err
}

// Release returns a claimed row to pending without counting the attempt. It is
// used when delivery is impossible for a reason that is not the recipient's
// fault (no provider configured), so the notification is not burned.
func (s *Store) Release(ctx context.Context, id int64, delay time.Duration) error {
	next := time.Now().UTC().Add(delay)
	_, err := s.pool.Exec(ctx, `
		UPDATE push_notifications
		SET status = 'pending', next_attempt_at = $2, claimed_at = NULL,
		    attempts = GREATEST(attempts - 1, 0)
		WHERE id = $1 AND status = 'sending'`, id, next)
	return err
}

// InvalidateToken deletes a device token the provider reported as unregistered.
// The client re-registers with PUT /v1/devices/{id}/push-token after the next
// launch, so keeping the row would only produce more failed sends. voip picks
// the PushKit table; deleting a token never touches the other kind.
func (s *Store) InvalidateToken(ctx context.Context, deviceID string, voip bool) error {
	if voip {
		_, err := s.pool.Exec(ctx, `DELETE FROM push_voip_tokens WHERE device_id = $1`, deviceID)
		return err
	}
	_, err := s.pool.Exec(ctx, `DELETE FROM push_tokens WHERE device_id = $1`, deviceID)
	return err
}

// UpsertPushToken stores an alert token and its APNs environment. It is the
// implementation the API handler should call for voip=false registrations.
func (s *Store) UpsertPushToken(ctx context.Context, deviceID, provider, token, environment string) error {
	if err := ValidateRegistration(provider, token, environment, false); err != nil {
		return err
	}
	env, err := NormalizeEnvironment(environment)
	if err != nil {
		return err
	}
	_, err = s.pool.Exec(ctx, `
		INSERT INTO push_tokens (device_id, provider, token, environment, updated_at)
		VALUES ($1, $2, $3, $4, now())
		ON CONFLICT (device_id) DO UPDATE
		SET provider = EXCLUDED.provider, token = EXCLUDED.token,
		    environment = EXCLUDED.environment, updated_at = now()`,
		deviceID, provider, token, env)
	return err
}

// UpsertVoIPToken stores a PushKit token. It lives in its own table because a
// device has two independent tokens (alert and VoIP) and push_tokens is keyed
// by device_id. iOS must report environment for signed builds exactly as it
// does for the alert token.
func (s *Store) UpsertVoIPToken(ctx context.Context, deviceID, provider, token, environment string) error {
	if err := ValidateRegistration(provider, token, environment, true); err != nil {
		return err
	}
	env, err := NormalizeEnvironment(environment)
	if err != nil {
		return err
	}
	_, err = s.pool.Exec(ctx, `
		INSERT INTO push_voip_tokens (device_id, provider, token, environment, updated_at)
		VALUES ($1, $2, $3, $4, now())
		ON CONFLICT (device_id) DO UPDATE
		SET provider = EXCLUDED.provider, token = EXCLUDED.token,
		    environment = EXCLUDED.environment, updated_at = now()`,
		deviceID, provider, token, env)
	return err
}

// DeletePushTokens removes both the alert and the PushKit token of a device.
// The API's DELETE /v1/devices/{id}/push-token should call it.
func (s *Store) DeletePushTokens(ctx context.Context, deviceID string) error {
	if _, err := s.pool.Exec(ctx, `DELETE FROM push_voip_tokens WHERE device_id = $1`, deviceID); err != nil {
		return err
	}
	_, err := s.pool.Exec(ctx, `DELETE FROM push_tokens WHERE device_id = $1`, deviceID)
	return err
}

// RequeueStale recovers rows stuck in sending because a dispatcher died between
// Claim and MarkSent. Their attempt is not counted: the provider may never have
// been contacted.
func (s *Store) RequeueStale(ctx context.Context, olderThan time.Duration) (int64, error) {
	if olderThan <= 0 {
		olderThan = 2 * time.Minute
	}
	cutoff := time.Now().UTC().Add(-olderThan)
	tag, err := s.pool.Exec(ctx, `
		UPDATE push_notifications
		SET status = 'pending', claimed_at = NULL,
		    attempts = GREATEST(attempts - 1, 0), next_attempt_at = now()
		WHERE status = 'sending' AND claimed_at < $1`, cutoff)
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}

// Purge deletes finished rows older than before. Sent and dead rows are only
// kept for observation and debugging; pending/failed/sending rows are never
// touched.
func (s *Store) Purge(ctx context.Context, before time.Time) (int64, error) {
	tag, err := s.pool.Exec(ctx, `
		DELETE FROM push_notifications
		WHERE status IN ('sent', 'dead') AND created_at < $1`, before)
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}

// ChatRecipients lists the devices that should be notified about an event in a
// chat: every active device of every current member that has a registered push
// token, except the originating device. Members who left are excluded; users
// with several devices get one row per device, so a message wakes each of them.
func (s *Store) ChatRecipients(ctx context.Context, chatID, excludeDeviceID string) ([]Recipient, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT d.user_id, d.id
		FROM chat_members cm
		JOIN devices d ON d.user_id = cm.user_id
		JOIN push_tokens pt ON pt.device_id = d.id
		WHERE cm.chat_id = $1
		  AND cm.left_at IS NULL
		  AND d.revoked_at IS NULL
		  AND d.id <> $2
		ORDER BY d.id`, chatID, excludeDeviceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Recipient
	for rows.Next() {
		var r Recipient
		if err := rows.Scan(&r.UserID, &r.DeviceID); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// DevicesForUsers lists the token-bearing active devices of the given users.
// It is the recipient lookup for call events, which are addressed to specific
// participants rather than to all members of a chat.
func (s *Store) DevicesForUsers(ctx context.Context, userIDs []string) ([]Recipient, error) {
	if len(userIDs) == 0 {
		return nil, nil
	}
	rows, err := s.pool.Query(ctx, `
		SELECT d.user_id, d.id
		FROM devices d
		JOIN push_tokens pt ON pt.device_id = d.id
		WHERE d.user_id = ANY($1) AND d.revoked_at IS NULL
		ORDER BY d.id`, userIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Recipient
	for rows.Next() {
		var r Recipient
		if err := rows.Scan(&r.UserID, &r.DeviceID); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// truncateCode bounds last_error to the column check.
func truncateCode(code string) string {
	if len(code) > 200 {
		return code[:200]
	}
	return code
}
