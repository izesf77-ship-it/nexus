package delivery

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/jackc/pgx/v5/pgconn"
	"log/slog"
	"strings"
)

const (
	// An MLS envelope can carry a media descriptor: thumbnail, key and file
	// metadata. 256 KiB covers a 24 KiB JPEG thumbnail after base64 and hex
	// encoding, while still bounding one row and one fan-out event.
	maxPayloadBytes = 256 * 1024
	maxSyncBatch    = 500
)

type Engine struct {
	store *Store
	log   *slog.Logger
}

func NewEngine(store *Store, log *slog.Logger) *Engine {
	return &Engine{store: store, log: log}
}

func (e *Engine) Store() *Store { return e.store }

// Send persists a message and enqueues one event per recipient device in the
// same PostgreSQL transaction. Either both happen or neither does.
func (e *Engine) Send(ctx context.Context, claims Claims, chatID string, req SendRequest) (SendResult, error) {
	if !ValidULID(chatID) {
		return SendResult{}, fmt.Errorf("%w: invalid chat id", ErrValidation)
	}
	if req.ClientMsgID == "" || len(req.ClientMsgID) > 128 {
		return SendResult{}, fmt.Errorf("%w: client_msg_id is required (max 128)", ErrValidation)
	}
	if req.Type == "" {
		req.Type = "text"
	}
	if len(req.Type) > 32 {
		return SendResult{}, fmt.Errorf("%w: type too long", ErrValidation)
	}
	if len(req.Payload) == 0 {
		req.Payload = json.RawMessage(`{}`)
	}
	if !json.Valid(req.Payload) {
		return SendResult{}, fmt.Errorf("%w: payload is not valid json", ErrValidation)
	}
	if len(req.Payload) > maxPayloadBytes {
		return SendResult{}, fmt.Errorf("%w: payload exceeds %d bytes", ErrValidation, maxPayloadBytes)
	}

	tx, err := e.store.Pool().Begin(ctx)
	if err != nil {
		return SendResult{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// Fast path: the request is a replay of an already committed send.
	if existing, ok, err := e.store.ExistingMessage(ctx, tx, claims.DeviceID, req.ClientMsgID); err != nil {
		return SendResult{}, err
	} else if ok {
		return existing, nil
	}

	if _, err := e.store.Membership(ctx, tx, chatID, claims.UserID); err != nil {
		return SendResult{}, err
	}

	chatSeq, err := e.store.BumpChatSeq(ctx, tx, chatID)
	if err != nil {
		return SendResult{}, err
	}

	msgID := NewULID()
	msg, err := e.store.InsertMessage(ctx, tx, msgID, chatID, chatSeq,
		claims.UserID, claims.DeviceID, req.ClientMsgID, req.Type, req.Payload, req.ReplyTo)
	if err != nil {
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) && pgErr.Code == "23505" {
			// Concurrent duplicate: roll back and return the winner.
			_ = tx.Rollback(ctx)
			existing, ok, lookupErr := e.store.ExistingMessage(ctx, e.store.Pool(), claims.DeviceID, req.ClientMsgID)
			if lookupErr != nil {
				return SendResult{}, lookupErr
			}
			if ok {
				return existing, nil
			}
		}
		return SendResult{}, err
	}

	body, err := json.Marshal(msg)
	if err != nil {
		return SendResult{}, err
	}

	devices, err := e.store.MemberDeviceIDs(ctx, tx, chatID, claims.DeviceID)
	if err != nil {
		return SendResult{}, err
	}
	for _, deviceID := range devices {
		seq, err := e.store.BumpDeviceSeq(ctx, tx, deviceID)
		if err != nil {
			return SendResult{}, err
		}
		if err := e.store.InsertOutbox(ctx, tx, deviceID, seq, NewULID(), "message.new", chatID, chatSeq, body); err != nil {
			return SendResult{}, err
		}
	}

	if err := tx.Commit(ctx); err != nil {
		return SendResult{}, err
	}
	e.log.Debug("message persisted", "message_id", msgID, "chat_id", chatID, "chat_seq", chatSeq, "devices", len(devices))
	return SendResult{MessageID: msgID, ChatSeq: chatSeq, CreatedAt: msg.CreatedAt}, nil
}

// Sync returns unacknowledged events after sinceSeq and the device head.
func (e *Engine) Sync(ctx context.Context, claims Claims, sinceSeq int64, limit int) ([]Envelope, int64, error) {
	if sinceSeq < 0 {
		return nil, 0, fmt.Errorf("%w: since_seq must be >= 0", ErrValidation)
	}
	if limit <= 0 || limit > maxSyncBatch {
		limit = maxSyncBatch
	}
	events, head, err := e.store.Sync(ctx, claims.DeviceID, sinceSeq, limit)
	if err != nil {
		return nil, 0, err
	}
	if sinceSeq > head {
		return nil, head, fmt.Errorf("%w: since_seq %d is ahead of head %d", ErrGap, sinceSeq, head)
	}
	return events, head, nil
}

func (e *Engine) Ack(ctx context.Context, claims Claims, seq int64) error {
	if seq < 0 {
		return fmt.Errorf("%w: seq must be >= 0", ErrValidation)
	}
	return e.store.Ack(ctx, claims.DeviceID, seq)
}

// AckWithReceipts is Ack plus the per-chat delivery marker the sender reads.
// The update and the marker move together, so a crash cannot acknowledge a
// message without also recording that it reached the device.
func (e *Engine) AckWithReceipts(ctx context.Context, claims Claims, seq int64) (map[string]int64, error) {
	if seq < 0 {
		return nil, fmt.Errorf("%w: seq must be >= 0", ErrValidation)
	}
	return e.store.AckWithReceipts(ctx, claims.DeviceID, claims.UserID, seq)
}

// DetectGap reports the contiguous range problem between a client cursor and
// the next received seq. Used by clients and by tests.
func DetectGap(expected, received int64) bool { return received > expected }

// NormalizeToken accepts "Bearer x" or "x".
func NormalizeToken(header string) (string, bool) {
	header = strings.TrimSpace(header)
	if header == "" {
		return "", false
	}
	if rest, ok := strings.CutPrefix(header, "Bearer "); ok {
		return strings.TrimSpace(rest), true
	}
	return header, true
}
