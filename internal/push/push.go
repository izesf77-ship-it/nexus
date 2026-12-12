// Package push delivers privacy-preserving notifications through APNs and FCM.
//
// The contract comes from ADR-0009: the push payload may contain only an
// opaque chat/message/call id and the notification kind. It never contains
// message text, MLS ciphertext, keys or sender-supplied strings, because APNs
// and FCM (and anyone who can read their logs) would see it. A client that
// receives a push fetches and decrypts the message itself.
//
// Delivery is asynchronous by design:
//
//  1. API code calls Service (or Store.Enqueue) to write a row per recipient
//     device. That row is idempotent per opaque event id.
//  2. A Dispatcher worker claims due rows with FOR UPDATE SKIP LOCKED, so any
//     number of workers and API instances can share the queue.
//  3. A configured Provider (APNs HTTP/2, FCM HTTP v1) sends the generic alert
//     or data-only message. Transient failures are retried with exponential
//     backoff; a token the provider reports as unregistered is deleted.
//
// Providers are honest about being unconfigured: without credentials every
// send returns ErrNotConfigured and the dispatcher releases the row instead of
// marking it sent. A notification that was never delivered is never reported
// as delivered.
package push

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"time"
)

// Kind is the only notification taxonomy that may reach a provider.
type Kind string

const (
	KindMessage    Kind = "message"
	KindCall       Kind = "call"
	KindMissedCall Kind = "missed_call"
)

// Valid reports whether k is a kind the queue accepts.
func (k Kind) Valid() bool {
	switch k {
	case KindMessage, KindCall, KindMissedCall:
		return true
	}
	return false
}

// Status is the queue state of one notification.
type Status string

const (
	StatusPending Status = "pending"
	StatusSending Status = "sending"
	StatusSent    Status = "sent"
	StatusFailed  Status = "failed"
	StatusDead    Status = "dead"
)

// maxOpaqueIDLen bounds ids a caller may put in a notification. Real ids are
// 26-character ULIDs; the limit exists so a bug cannot push free text here.
const maxOpaqueIDLen = 128

// maxIdempotencyKeyLen mirrors the CHECK constraint in migration 0021.
const maxIdempotencyKeyLen = 256

// Notification is one queued push. There is deliberately no Title/Body/Text
// field: content has no path into this type, so it cannot leak into a payload.
type Notification struct {
	UserID   string
	DeviceID string
	Kind     Kind
	// ChatID and MessageID are set for KindMessage.
	ChatID    string
	MessageID string
	// CallID is set for KindCall and KindMissedCall.
	CallID string
	// IdempotencyKey is optional. When empty, Key derives one from the kind,
	// the device and the opaque event id.
	IdempotencyKey string
	// CreatedAt is optional; Store.Enqueue lets the database default it.
	CreatedAt time.Time
}

// Validate rejects notifications that cannot be delivered or that violate the
// privacy contract. Unknown kinds and content-bearing fields do not exist in
// the type, so validation is about references and bounds.
func (n Notification) Validate() error {
	if strings.TrimSpace(n.UserID) == "" {
		return errors.New("push: user_id is required")
	}
	if strings.TrimSpace(n.DeviceID) == "" {
		return errors.New("push: device_id is required")
	}
	if !n.Kind.Valid() {
		return fmt.Errorf("push: unknown kind %q", n.Kind)
	}
	for _, f := range []struct {
		name string
		val  string
	}{
		{"chat_id", n.ChatID}, {"message_id", n.MessageID}, {"call_id", n.CallID},
	} {
		if len(f.val) > maxOpaqueIDLen {
			return fmt.Errorf("push: %s is longer than %d characters", f.name, maxOpaqueIDLen)
		}
	}
	switch n.Kind {
	case KindMessage:
		if n.ChatID == "" || n.MessageID == "" {
			return errors.New("push: a message notification requires chat_id and message_id")
		}
		if n.CallID != "" {
			return errors.New("push: a message notification must not carry call_id")
		}
	case KindCall, KindMissedCall:
		if n.CallID == "" {
			return fmt.Errorf("push: a %s notification requires call_id", n.Kind)
		}
		if n.MessageID != "" {
			return fmt.Errorf("push: a %s notification must not carry message_id", n.Kind)
		}
	}
	if n.IdempotencyKey != "" && len(n.IdempotencyKey) > maxIdempotencyKeyLen {
		return fmt.Errorf("push: idempotency_key is longer than %d characters", maxIdempotencyKeyLen)
	}
	return nil
}

// Key returns the idempotency key for the notification: an explicit one when
// the caller set it, otherwise a deterministic per-device key. Re-enqueueing
// the same event for the same device is a no-op at the database level.
func (n Notification) Key() string {
	if n.IdempotencyKey != "" {
		return n.IdempotencyKey
	}
	ref := n.MessageID
	if n.Kind != KindMessage {
		ref = n.CallID
	}
	return string(n.Kind) + ":" + n.DeviceID + ":" + ref
}

// Token is the push credential of one device, read from push_tokens or (for
// PushKit) push_voip_tokens.
type Token struct {
	// Provider is "apns" or "fcm", matching the push_tokens.provider check.
	Provider string
	// Value is the raw device token. It is a secret-ish identifier: never log it.
	Value string
	// Environment is "sandbox" or "production" (APNs only).
	Environment string
	// VoIP marks a PushKit token from push_voip_tokens: APNs needs the .voip
	// topic and the voip push type for it.
	VoIP bool
}

// Registration validation limits. Device tokens are hex (APNs) or long opaque
// strings (FCM); 16 is the same lower bound the old handler enforced.
const (
	minTokenLen = 16
	maxTokenLen = 4096
)

// ValidateRegistration checks one client token registration. The API handler
// should apply defaults first (environment "production", voip false) and reject
// a bad body with 400 instead of storing a token that can never be delivered.
func ValidateRegistration(provider, token, environment string, voip bool) error {
	switch provider {
	case "apns", "fcm":
	default:
		return fmt.Errorf("push: provider must be apns or fcm, got %q", provider)
	}
	if len(strings.TrimSpace(token)) < minTokenLen {
		return errors.New("push: token is too short")
	}
	if len(token) > maxTokenLen {
		return errors.New("push: token is too long")
	}
	if environment != "" && environment != "sandbox" && environment != "production" {
		return fmt.Errorf("push: environment must be sandbox or production, got %q", environment)
	}
	if voip && provider != "apns" {
		return errors.New("push: voip tokens must use provider apns")
	}
	return nil
}

// NormalizeEnvironment maps a client value to the stored one: "production" when
// empty, otherwise the value must already be valid.
func NormalizeEnvironment(environment string) (string, error) {
	switch environment {
	case "":
		return "production", nil
	case "sandbox", "production":
		return environment, nil
	default:
		return "", fmt.Errorf("push: environment must be sandbox or production, got %q", environment)
	}
}

// Job is one claimed notification together with the device token it must go
// to. Token is nil when the device has no registered token; the dispatcher
// marks that row dead instead of sending it.
type Job struct {
	ID       int64
	Attempts int
	Notification
	Token *Token
}

// Recipient is a (user, device) pair that should receive a notification.
type Recipient struct {
	UserID   string
	DeviceID string
}

// Provider sends one job. Implementations must be safe for concurrent use and
// must return ErrTokenInvalid (wrapped) when the provider reports that the
// device token is unregistered, so the dispatcher can delete it.
type Provider interface {
	// Name matches push_tokens.provider: "apns" or "fcm".
	Name() string
	Send(ctx context.Context, job Job) error
}

// IsPermanent reports whether err is a failure that retrying cannot fix.
// The dispatcher marks such a row dead immediately and records the code.
func IsPermanent(err error) bool {
	var de *DeliveryError
	if errors.As(err, &de) {
		return de.Permanent
	}
	return false
}

// codeOf reduces an error to a short, safe code for the last_error column and
// for logs. It never returns a URL, a token or a payload fragment.
func codeOf(err error) string {
	if err == nil {
		return ""
	}
	var de *DeliveryError
	if errors.As(err, &de) && de.Code != "" {
		if de.Status > 0 {
			return fmt.Sprintf("%s_%d", de.Code, de.Status)
		}
		return de.Code
	}
	switch {
	case errors.Is(err, ErrNotConfigured):
		return "not_configured"
	case errors.Is(err, context.Canceled):
		return "canceled"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	}
	return "delivery_failed"
}

// pathEscape is the escaping providers use for a device token in a URL path.
// Device tokens are hex for APNs and base64url-ish for FCM; escaping is cheap
// insurance against a malformed row becoming a path traversal.
func pathEscape(s string) string { return url.PathEscape(s) }

// clampDuration keeps an externally supplied duration sane.
func clampDuration(d, def time.Duration) time.Duration {
	if d <= 0 {
		return def
	}
	return d
}
