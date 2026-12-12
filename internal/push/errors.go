package push

import (
	"errors"
	"fmt"
)

var (
	// ErrNotConfigured means no credentials are available, so a send cannot be
	// attempted. It is never "success": the dispatcher keeps the row queued
	// (releasing its claim) instead of marking it sent.
	ErrNotConfigured = errors.New("push delivery is not configured")

	// ErrTokenInvalid means the provider explicitly reported the device token
	// as unregistered (APNs 410 Unregistered, FCM UNREGISTERED). The token row
	// is deleted so future notifications for that device are not queued.
	ErrTokenInvalid = errors.New("push token is no longer valid")
)

// DeliveryError is the only error type providers return. It is deliberately
// terse: it carries a provider, an HTTP-ish status and a short code, never the
// response body, the request URL (which contains the device token) or the
// payload. Code is what reaches logs and the last_error column.
type DeliveryError struct {
	// Provider is "apns" or "fcm".
	Provider string
	// Status is the HTTP status when there was one, zero for transport errors.
	Status int
	// Code is a short stable identifier such as "Unregistered", "BadDeviceToken",
	// "network", "timeout", "unauthenticated".
	Code string
	// Permanent is true when retrying the same request cannot succeed.
	Permanent bool
	// Err is the wrapped cause. It may be inspected with errors.Is/As but must
	// not be logged: a net/http error string includes the request URL, and the
	// URL contains the device token.
	Err error
}

func (e *DeliveryError) Error() string {
	if e.Provider == "" && e.Code == "" {
		return "push delivery failed"
	}
	if e.Status > 0 {
		return fmt.Sprintf("push delivery failed: provider=%s status=%d code=%s", e.Provider, e.Status, e.Code)
	}
	return fmt.Sprintf("push delivery failed: provider=%s code=%s", e.Provider, e.Code)
}

func (e *DeliveryError) Unwrap() error { return e.Err }

// temporaryError is a retryable provider failure.
func temporaryError(provider string, status int, code string) *DeliveryError {
	return &DeliveryError{Provider: provider, Status: status, Code: code}
}

// permanentError is a failure retrying cannot fix. It does not claim the token
// is invalid: a wrong APNs environment or bundle id also produces 400/403 and
// must not delete a token that is actually fine.
func permanentError(provider string, status int, code string) *DeliveryError {
	return &DeliveryError{Provider: provider, Status: status, Code: code, Permanent: true}
}

// tokenInvalidError marks a token the provider said is no longer registered.
// The dispatcher deletes it from push_tokens and marks the row dead.
func tokenInvalidError(provider string, status int, code string) *DeliveryError {
	return &DeliveryError{
		Provider: provider, Status: status, Code: code, Permanent: true,
		Err: ErrTokenInvalid,
	}
}

// safeCode reduces a provider-supplied string to a short identifier made of
// letters, digits, underscore, dash and dot, capped at 64 bytes. Provider
// response bodies are untrusted input for logs and the last_error column.
func safeCode(s string) string {
	if len(s) > 64 {
		s = s[:64]
	}
	if s == "" {
		return "unknown"
	}
	for _, r := range s {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '_' || r == '-' || r == '.':
		default:
			return "unknown"
		}
	}
	return s
}
