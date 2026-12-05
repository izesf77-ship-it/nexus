package delivery

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// querier is satisfied by *pgxpool.Pool and pgx.Tx.
type querier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
}

type Store struct {
	pool *pgxpool.Pool
}

func NewStore(pool *pgxpool.Pool) *Store { return &Store{pool: pool} }

func (s *Store) Pool() *pgxpool.Pool { return s.pool }

// Authenticate resolves a token hash to a live device.
func (s *Store) Authenticate(ctx context.Context, tokenHash []byte) (Claims, error) {
	var c Claims
	err := s.pool.QueryRow(ctx, `
		SELECT user_id, id FROM devices
		WHERE auth_token_hash = $1 AND revoked_at IS NULL`, tokenHash).Scan(&c.UserID, &c.DeviceID)
	if errors.Is(err, pgx.ErrNoRows) {
		return Claims{}, ErrUnauthorized
	}
	if err != nil {
		return Claims{}, err
	}
	return c, nil
}

// ExistingMessage returns the stored message for an idempotency key.
func (s *Store) ExistingMessage(ctx context.Context, q querier, deviceID, clientMsgID string) (SendResult, bool, error) {
	var r SendResult
	err := q.QueryRow(ctx, `
		SELECT id, chat_seq, created_at FROM messages
		WHERE sender_device_id = $1 AND client_msg_id = $2`, deviceID, clientMsgID).
		Scan(&r.MessageID, &r.ChatSeq, &r.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return SendResult{}, false, nil
	}
	if err != nil {
		return SendResult{}, false, err
	}
	r.Duplicate = true
	return r, true, nil
}

func (s *Store) Membership(ctx context.Context, q querier, chatID, userID string) (string, error) {
	var role string
	err := q.QueryRow(ctx, `
		SELECT role FROM chat_members
		WHERE chat_id = $1 AND user_id = $2 AND left_at IS NULL`, chatID, userID).Scan(&role)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", ErrForbidden
	}
	return role, err
}

// BumpChatSeq follows ADR-0004 option 1: UPDATE ... RETURNING. The row lock
// serialises sends within a chat and is the known hotspot measured by POC A.
func (s *Store) BumpChatSeq(ctx context.Context, tx pgx.Tx, chatID string) (int64, error) {
	var seq int64
	err := tx.QueryRow(ctx, `
		UPDATE chats SET last_seq = last_seq + 1, updated_at = now()
		WHERE id = $1 AND deleted_at IS NULL
		RETURNING last_seq`, chatID).Scan(&seq)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, ErrChatDeleted
	}
	return seq, err
}

func (s *Store) InsertMessage(ctx context.Context, tx pgx.Tx, id, chatID string, chatSeq int64,
	senderID, deviceID, clientMsgID, msgType string, payload []byte, replyTo *string) (MessagePayload, error) {
	var createdAt time.Time
	err := tx.QueryRow(ctx, `
		INSERT INTO messages (id, chat_id, chat_seq, sender_id, sender_device_id, client_msg_id, type, payload, reply_to)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb, $9)
		RETURNING created_at`, id, chatID, chatSeq, senderID, deviceID, clientMsgID, msgType, payload, replyTo).
		Scan(&createdAt)
	if err != nil {
		return MessagePayload{}, err
	}
	return MessagePayload{
		MessageID:      id,
		ChatID:         chatID,
		ChatSeq:        chatSeq,
		SenderID:       senderID,
		SenderDeviceID: deviceID,
		ClientMsgID:    clientMsgID,
		Type:           msgType,
		Body:           payload,
		ReplyTo:        replyTo,
		CreatedAt:      createdAt,
	}, nil
}

// MemberDeviceIDs lists active devices of all current members, excluding the
// originating device (which already has the HTTP response).
func (s *Store) MemberDeviceIDs(ctx context.Context, q querier, chatID, excludeDeviceID string) ([]string, error) {
	rows, err := q.Query(ctx, `
		SELECT d.id
		FROM chat_members m
		JOIN devices d ON d.user_id = m.user_id
		WHERE m.chat_id = $1 AND m.left_at IS NULL
		  AND d.revoked_at IS NULL AND d.id <> $2
		ORDER BY d.id`, chatID, excludeDeviceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

func (s *Store) BumpDeviceSeq(ctx context.Context, tx pgx.Tx, deviceID string) (int64, error) {
	var seq int64
	err := tx.QueryRow(ctx, `
		UPDATE devices SET last_seq = last_seq + 1
		WHERE id = $1 AND revoked_at IS NULL
		RETURNING last_seq`, deviceID).Scan(&seq)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, ErrNotFound
	}
	return seq, err
}

func (s *Store) InsertOutbox(ctx context.Context, tx pgx.Tx, deviceID string, seq int64,
	eventID, typ, chatID string, chatSeq int64, payload []byte) error {
	_, err := tx.Exec(ctx, `
		INSERT INTO device_outbox (device_id, seq, event_id, type, chat_id, chat_seq, payload)
		VALUES ($1, $2, $3, $4, $5, NULLIF($6, 0), $7::jsonb)`,
		deviceID, seq, eventID, typ, chatID, chatSeq, payload)
	return err
}

// Sync returns unacknowledged events after sinceSeq in seq order.
func (s *Store) Sync(ctx context.Context, deviceID string, sinceSeq int64, limit int) ([]Envelope, int64, error) {
	var head int64
	if err := s.pool.QueryRow(ctx, `SELECT last_seq FROM devices WHERE id = $1`, deviceID).Scan(&head); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, 0, ErrNotFound
		}
		return nil, 0, err
	}
	rows, err := s.pool.Query(ctx, `
		SELECT seq, event_id, type, coalesce(chat_id, ''), payload, created_at
		FROM device_outbox
		WHERE device_id = $1 AND seq > $2 AND acked_at IS NULL
		ORDER BY seq
		LIMIT $3`, deviceID, sinceSeq, limit)
	if err != nil {
		return nil, head, err
	}
	defer rows.Close()
	var out []Envelope
	for rows.Next() {
		var e Envelope
		var payload []byte
		if err := rows.Scan(&e.Seq, &e.EventID, &e.Type, &e.ChatID, &payload, &e.CreatedAt); err != nil {
			return nil, head, err
		}
		e.Payload = payload
		out = append(out, e)
	}
	return out, head, rows.Err()
}

// AckWithReceipts confirms everything up to seq and, in the same transaction,
// advances the per-user delivery marker. It returns the highest chat_seq that
// this call actually acknowledged per chat — a repeated ACK returns an empty
// map, so the sender is not told the same delivery twice.
func (s *Store) AckWithReceipts(ctx context.Context, deviceID, userID string, seq int64) (map[string]int64, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	rows, err := tx.Query(ctx, `
		WITH acked AS (
			UPDATE device_outbox
			SET acked_at = now(), delivered_at = coalesce(delivered_at, now()), claimed_at = NULL
			WHERE device_id = $1 AND seq <= $2 AND acked_at IS NULL
			RETURNING chat_id, chat_seq
		)
		SELECT chat_id, max(chat_seq)
		FROM acked
		WHERE chat_id IS NOT NULL AND chat_seq IS NOT NULL
		GROUP BY chat_id`, deviceID, seq)
	if err != nil {
		return nil, err
	}
	receipts := map[string]int64{}
	for rows.Next() {
		var chatID string
		var chatSeq int64
		if err := rows.Scan(&chatID, &chatSeq); err != nil {
			rows.Close()
			return nil, err
		}
		receipts[chatID] = chatSeq
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}

	for chatID, chatSeq := range receipts {
		if _, err := tx.Exec(ctx, `
			INSERT INTO delivery_state (chat_id, user_id, delivered_seq, updated_at)
			VALUES ($1, $2, $3, now())
			ON CONFLICT (chat_id, user_id) DO UPDATE
			SET delivered_seq = GREATEST(delivery_state.delivered_seq, EXCLUDED.delivered_seq),
			    updated_at = now()`, chatID, userID, chatSeq); err != nil {
			return nil, err
		}
		// The sender learns about delivery from the same transaction that
		// acknowledged the event. Both the REST ACK and the WebSocket ACK go
		// through here; doing it only in the HTTP handler left every real
		// client — which acks over the socket — without a second tick.
		if err := s.fanOutDelivered(ctx, tx, chatID, deviceID, userID, chatSeq); err != nil {
			return nil, err
		}
	}

	if _, err := tx.Exec(ctx, `
		UPDATE devices SET last_acked_seq = GREATEST(last_acked_seq, $2) WHERE id = $1`, deviceID, seq); err != nil {
		return nil, err
	}
	if err := tx.Commit(ctx); err != nil {
		return nil, err
	}
	return receipts, nil
}

// fanOutDelivered queues a chat.delivered event for every live-capable device
// in the chat except the one that just acknowledged. It runs inside the ACK
// transaction, so "the message is marked delivered" and "the sender was told"
// cannot disagree.
func (s *Store) fanOutDelivered(ctx context.Context, tx pgx.Tx, chatID, exceptDevice, userID string, chatSeq int64) error {
	rows, err := tx.Query(ctx, `
		SELECT d.id FROM devices d
		JOIN chat_members cm ON cm.user_id = d.user_id AND cm.chat_id = $1 AND cm.left_at IS NULL
		WHERE d.revoked_at IS NULL AND d.id <> $2`, chatID, exceptDevice)
	if err != nil {
		return err
	}
	var devices []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		devices = append(devices, id)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}

	payload, err := json.Marshal(map[string]any{
		"chat_id":      chatID,
		"user_id":      userID,
		"seq":          chatSeq,
		"delivered_at": time.Now().UTC().Format(time.RFC3339),
	})
	if err != nil {
		return err
	}
	for _, id := range devices {
		seq, err := s.BumpDeviceSeq(ctx, tx, id)
		if err != nil {
			return err
		}
		if err := s.InsertOutbox(ctx, tx, id, seq, NewULID(), "chat.delivered", chatID, 0, payload); err != nil {
			return err
		}
	}
	return nil
}

// Ack confirms that the client persisted everything up to seq.
func (s *Store) Ack(ctx context.Context, deviceID string, seq int64) error {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		UPDATE device_outbox
		SET acked_at = now(), delivered_at = coalesce(delivered_at, now()), claimed_at = NULL
		WHERE device_id = $1 AND seq <= $2 AND acked_at IS NULL`, deviceID, seq); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `
		UPDATE devices SET last_acked_seq = GREATEST(last_acked_seq, $2) WHERE id = $1`, deviceID, seq); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

type Claimed struct {
	DeviceID string
	Envelope
	Attempts int
}

// Claim takes the lowest pending seq per device using SKIP LOCKED. A device is
// never claimed twice concurrently, which is what keeps per-device order.
func (s *Store) Claim(ctx context.Context, workerID string, limit int, leaseSeconds int) ([]Claimed, error) {
	rows, err := s.pool.Query(ctx, `
		WITH head AS (
			SELECT device_id, min(seq) AS seq
			FROM device_outbox
			WHERE delivered_at IS NULL AND acked_at IS NULL
			GROUP BY device_id
		),
		picked AS (
			SELECT o.device_id, o.seq
			FROM device_outbox o
			JOIN head h ON h.device_id = o.device_id AND h.seq = o.seq
			WHERE o.next_attempt_at <= now()
			  AND (o.claimed_at IS NULL OR o.claimed_at < now() - make_interval(secs => $3))
			ORDER BY o.seq
			LIMIT $1
			FOR UPDATE OF o SKIP LOCKED
		)
		UPDATE device_outbox d
		SET claimed_at = now(), claimed_by = $2
		FROM picked p
		WHERE d.device_id = p.device_id AND d.seq = p.seq
		RETURNING d.device_id, d.seq, d.event_id, d.type, coalesce(d.chat_id, ''), d.payload, d.created_at, d.attempts`,
		limit, workerID, leaseSeconds)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Claimed
	for rows.Next() {
		var c Claimed
		var payload []byte
		if err := rows.Scan(&c.DeviceID, &c.Seq, &c.EventID, &c.Type, &c.ChatID, &payload, &c.CreatedAt, &c.Attempts); err != nil {
			return nil, err
		}
		c.Payload = payload
		out = append(out, c)
	}
	return out, rows.Err()
}

func (s *Store) MarkDelivered(ctx context.Context, deviceID string, seq int64) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE device_outbox
		SET delivered_at = now(), claimed_at = NULL
		WHERE device_id = $1 AND seq = $2 AND acked_at IS NULL`, deviceID, seq)
	return err
}

// ScheduleRetry applies bounded exponential backoff. After maxAttempts the row
// is parked; it is still returned by Sync, so parking never loses data.
func (s *Store) ScheduleRetry(ctx context.Context, deviceID string, seq int64, attempts, maxAttempts int, delayMS int) error {
	if attempts+1 >= maxAttempts {
		_, err := s.pool.Exec(ctx, `
			UPDATE device_outbox
			SET attempts = attempts + 1, claimed_at = NULL,
			    next_attempt_at = now() + interval '1 hour'
			WHERE device_id = $1 AND seq = $2 AND acked_at IS NULL`, deviceID, seq)
		return err
	}
	_, err := s.pool.Exec(ctx, `
		UPDATE device_outbox
		SET attempts = attempts + 1, claimed_at = NULL,
		    next_attempt_at = now() + make_interval(secs => $3::double precision / 1000.0)
		WHERE device_id = $1 AND seq = $2 AND acked_at IS NULL`, deviceID, seq, delayMS)
	return err
}

func (s *Store) PendingCount(ctx context.Context, deviceID string) (int, error) {
	var n int
	err := s.pool.QueryRow(ctx, `
		SELECT count(*) FROM device_outbox
		WHERE device_id = $1 AND acked_at IS NULL`, deviceID).Scan(&n)
	return n, err
}
