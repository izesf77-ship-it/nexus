// Package email delivers transactional mail through a replaceable provider.
//
// Business code depends on Provider, never on SMTP. Swapping Postmark for SES,
// or for a local MailHog during development, is a configuration change.
//
// Two rules are enforced here rather than left to callers:
//
//   - a message body is never logged, and provider errors are reduced to a
//     code, because the body contains a one-time code;
//   - "not configured" is an error, not a silent success. A product that says
//     "check your email" while dropping the message is worse than one that
//     says delivery is unavailable.
package email

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

var (
	// ErrNotConfigured means no provider was configured. Callers turn this into
	// a visible "email delivery is unavailable" response.
	ErrNotConfigured = errors.New("email delivery is not configured")
	// ErrSuppressed means the address hard-bounced before.
	ErrSuppressed = errors.New("email address is suppressed")
)

// Message is a single transactional letter.
type Message struct {
	To      string
	Subject string
	Text    string
	HTML    string
	// Kind is a short tag for logs and metrics: "otp", "notice", "security".
	// It never contains the code or the address.
	Kind string
}

// DeliveryError distinguishes a permanent rejection (5xx, unknown mailbox)
// from a temporary one (4xx, timeout). Only permanent failures suppress an
// address.
type DeliveryError struct {
	Permanent bool
	Code      string
	// Phase is the SMTP step that failed: greet, tls, auth, mail, rcpt, data.
	// A 550 at rcpt means the mailbox is gone; the same 550 at auth means the
	// password is wrong. Callers that remember failures must tell them apart.
	Phase string
	Err   error
}

func (e *DeliveryError) Error() string {
	if e.Code != "" {
		return "email delivery failed (" + e.Code + ")"
	}
	return "email delivery failed"
}

func (e *DeliveryError) Unwrap() error { return e.Err }

// Provider sends one message. Implementations must be safe for concurrent use.
type Provider interface {
	Name() string
	Send(ctx context.Context, m Message) error
}

// Config is read from the environment. Secrets are never defaulted.
type Config struct {
	Provider string // smtp | file | disabled
	From     string
	FromName string

	SMTPHost     string
	SMTPPort     int
	SMTPUsername string
	SMTPPassword string
	SMTPTLS      string // starttls | tls | none

	FileDir string

	// Timeout bounds one delivery attempt. The HTTP request that triggered it
	// waits no longer than this.
	Timeout time.Duration
}

// FromEnv reads NEXUS_EMAIL_* and NEXUS_SMTP_*. Missing values stay empty; New
// decides whether the combination is usable.
func FromEnv() Config {
	port, _ := strconv.Atoi(os.Getenv("NEXUS_SMTP_PORT"))
	if port == 0 {
		port = 587
	}
	timeout, _ := time.ParseDuration(os.Getenv("NEXUS_EMAIL_TIMEOUT"))
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	provider := strings.ToLower(strings.TrimSpace(os.Getenv("NEXUS_EMAIL_PROVIDER")))
	if provider == "" {
		provider = "disabled"
	}
	return Config{
		Provider:     provider,
		From:         strings.TrimSpace(os.Getenv("NEXUS_EMAIL_FROM")),
		FromName:     strings.TrimSpace(os.Getenv("NEXUS_EMAIL_FROM_NAME")),
		SMTPHost:     strings.TrimSpace(os.Getenv("NEXUS_SMTP_HOST")),
		SMTPPort:     port,
		SMTPUsername: os.Getenv("NEXUS_SMTP_USERNAME"),
		SMTPPassword: os.Getenv("NEXUS_SMTP_PASSWORD"),
		SMTPTLS:      strings.ToLower(strings.TrimSpace(os.Getenv("NEXUS_SMTP_TLS"))),
		FileDir:      strings.TrimSpace(os.Getenv("NEXUS_EMAIL_FILE_DIR")),
		Timeout:      timeout,
	}
}

// New builds the configured provider. A misconfiguration is an error at
// startup, not a surprise at the first registration.
func New(cfg Config) (Provider, error) {
	if cfg.Timeout <= 0 {
		cfg.Timeout = 10 * time.Second
	}
	switch cfg.Provider {
	case "", "disabled":
		return Disabled{}, nil
	case "file":
		if cfg.FileDir == "" {
			return nil, fmt.Errorf("NEXUS_EMAIL_FILE_DIR is required for the file provider")
		}
		return NewFile(cfg.FileDir)
	case "smtp":
		if cfg.SMTPHost == "" || cfg.From == "" {
			return nil, fmt.Errorf("NEXUS_SMTP_HOST and NEXUS_EMAIL_FROM are required for SMTP")
		}
		if cfg.SMTPTLS == "" {
			cfg.SMTPTLS = "starttls"
		}
		if cfg.SMTPTLS != "starttls" && cfg.SMTPTLS != "tls" && cfg.SMTPTLS != "none" {
			return nil, fmt.Errorf("NEXUS_SMTP_TLS must be starttls, tls or none")
		}
		if cfg.SMTPTLS == "none" && cfg.SMTPHost != "localhost" && cfg.SMTPHost != "127.0.0.1" {
			return nil, fmt.Errorf("NEXUS_SMTP_TLS=none is only allowed for localhost")
		}
		return NewSMTP(cfg), nil
	default:
		return nil, fmt.Errorf("unknown NEXUS_EMAIL_PROVIDER %q", cfg.Provider)
	}
}

// Disabled is the honest default. Registration refuses to start rather than
// pretending a letter went out.
type Disabled struct{}

func (Disabled) Name() string { return "disabled" }
func (Disabled) Send(context.Context, Message) error {
	return ErrNotConfigured
}

// Status is what the API may tell a client about delivery, without leaking
// provider details.
type Status struct {
	Configured bool   `json:"configured"`
	Provider   string `json:"provider"`
}

func StatusOf(p Provider) Status {
	if p == nil {
		return Status{Configured: false, Provider: "disabled"}
	}
	if _, ok := p.(Disabled); ok {
		return Status{Configured: false, Provider: "disabled"}
	}
	return Status{Configured: true, Provider: p.Name()}
}
