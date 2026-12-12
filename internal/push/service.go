package push

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
)

// Service is the integration surface for API code. It resolves recipients from
// the database and enqueues one notification per device; it never sends inside
// the HTTP request, so a slow provider cannot slow down a message send.
//
// Failure policy: enqueue errors are logged and counted, not returned as a
// reason to fail the request that already committed the message. Callers that
// care can inspect the error and the count.
type Service struct {
	store *Store
	log   *slog.Logger
}

// NewService builds the queue-facing service. log may be nil.
func NewService(store *Store, log *slog.Logger) *Service {
	if log == nil {
		log = slog.Default()
	}
	return &Service{store: store, log: log}
}

// NotifyChatMessage queues "new message" pushes for every chat member's active
// push-capable device except the device that sent the message. Call it after
// the message transaction committed:
//
//	if err := s.delivery.Send(...); err == nil {
//	    go func() { _, _ = pushService.NotifyChatMessage(ctx, chatID, res.MessageID, c.DeviceID) }()
//	}
//
// The idempotency key is derived from (kind, device, message id), so a retried
// send of the same message produces no second notification.
func (s *Service) NotifyChatMessage(ctx context.Context, chatID, messageID, senderDeviceID string) (int, error) {
	if chatID == "" || messageID == "" {
		return 0, errors.New("push: chat_id and message_id are required")
	}
	recipients, err := s.store.ChatRecipients(ctx, chatID, senderDeviceID)
	if err != nil {
		return 0, fmt.Errorf("push: resolve chat recipients: %w", err)
	}
	return s.enqueueAll(ctx, recipients, func(r Recipient) Notification {
		return Notification{
			UserID: r.UserID, DeviceID: r.DeviceID,
			Kind: KindMessage, ChatID: chatID, MessageID: messageID,
		}
	})
}

// NotifyCall queues a call invite or missed-call push for the given
// participants. The caller passes the users that should ring (for an invite,
// normally everyone except the caller's own user); the service wakes each of
// their token-bearing devices. The opaque call id is the idempotency reference,
// so retries of the signalling event do not buzz twice.
func (s *Service) NotifyCall(ctx context.Context, kind Kind, chatID, callID string, participantUserIDs []string) (int, error) {
	if kind != KindCall && kind != KindMissedCall {
		return 0, fmt.Errorf("push: NotifyCall does not accept kind %q", kind)
	}
	if callID == "" {
		return 0, errors.New("push: call_id is required")
	}
	if len(participantUserIDs) == 0 {
		return 0, nil
	}
	recipients, err := s.store.DevicesForUsers(ctx, participantUserIDs)
	if err != nil {
		return 0, fmt.Errorf("push: resolve call recipients: %w", err)
	}
	return s.enqueueAll(ctx, recipients, func(r Recipient) Notification {
		return Notification{
			UserID: r.UserID, DeviceID: r.DeviceID,
			Kind: kind, ChatID: chatID, CallID: callID,
		}
	})
}

// NotifyUserDevices is the low-level variant for events that already name the
// target devices. It exists so call signalling code can decide the recipient
// set itself without giving up idempotency.
func (s *Service) NotifyUserDevices(ctx context.Context, n Notification) (bool, error) {
	_, created, err := s.store.Enqueue(ctx, n)
	if err != nil {
		s.log.Warn("push: enqueue failed", "kind", string(n.Kind), "err", codeOf(err))
		return false, err
	}
	return created, nil
}

func (s *Service) enqueueAll(ctx context.Context, recipients []Recipient, build func(Recipient) Notification) (int, error) {
	queued := 0
	var firstErr error
	for _, r := range recipients {
		if _, created, err := s.store.Enqueue(ctx, build(r)); err != nil {
			s.log.Warn("push: enqueue failed", "err", codeOf(err))
			if firstErr == nil {
				firstErr = err
			}
			continue
		} else if created {
			queued++
		}
	}
	return queued, firstErr
}
