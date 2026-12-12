package push

import (
	"errors"
	"fmt"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"time"
)

// Configuration is read from the environment; secrets are never defaulted and
// never placed in Config values that are logged. A provider is enabled only
// when every credential it needs is present; half-configured credentials are a
// startup error, because silently falling back to "disabled" would look like
// the product simply does not have notifications.
const (
	// APNs (HTTP/2 token-based auth, ES256 .p8 key).
	envAPNsKeyPath     = "NEXUS_APNS_KEY_PATH"
	envAPNsKeyID       = "NEXUS_APNS_KEY_ID"
	envAPNsTeamID      = "NEXUS_APNS_TEAM_ID"
	envAPNsTopic       = "NEXUS_APNS_TOPIC"
	envAPNsEnvironment = "NEXUS_APNS_ENVIRONMENT"
	envAPNsEndpoint    = "NEXUS_APNS_ENDPOINT" // optional, for tests/staging

	// FCM (HTTP v1, OAuth2 service account).
	envFCMServiceAccount = "NEXUS_FCM_SERVICE_ACCOUNT"
	envFCMProjectID      = "NEXUS_FCM_PROJECT_ID"
	envFCMEndpoint       = "NEXUS_FCM_ENDPOINT"  // optional, for tests/staging
	envFCMTokenURL       = "NEXUS_FCM_TOKEN_URL" // optional override of token_uri

	// Dispatcher and queue knobs.
	envPushEnabled     = "NEXUS_PUSH_ENABLED"
	envPushWorkers     = "NEXUS_PUSH_WORKERS"
	envPushBatch       = "NEXUS_PUSH_BATCH"
	envPushInterval    = "NEXUS_PUSH_INTERVAL"
	envPushMaxAttempts = "NEXUS_PUSH_MAX_ATTEMPTS"
	envPushTimeout     = "NEXUS_PUSH_TIMEOUT"
	envPushStaleAfter  = "NEXUS_PUSH_STALE_AFTER"
	envPushBaseBackoff = "NEXUS_PUSH_BASE_BACKOFF"
	envPushMaxBackoff  = "NEXUS_PUSH_MAX_BACKOFF"
	envPushRetention   = "NEXUS_PUSH_RETENTION"
)

// APNsConfig configures the Apple Push Notification service provider.
type APNsConfig struct {
	// KeyPath is the filesystem path of the .p8 auth key. It is read at startup
	// and never copied to logs or the database.
	KeyPath string
	// KeyID is the 10-character key identifier from the Apple Developer portal.
	KeyID string
	// TeamID is the 10-character Apple Developer team id.
	TeamID string
	// Topic is the app bundle id for alerts, e.g. com.nexus.messenger. VoIP
	// pushes use Topic + ".voip".
	Topic string
	// Environment is "sandbox" or "production". It has no default: a wrong
	// environment produces BadDeviceToken for every send, so the operator must
	// choose it explicitly.
	Environment string
	// Endpoint overrides the API host. Empty selects the environment default
	// (https://api.sandbox.push.apple.com or https://api.push.apple.com).
	Endpoint string
}

// FCMConfig configures the Firebase Cloud Messaging HTTP v1 provider.
type FCMConfig struct {
	// ServiceAccountPath is the filesystem path of the Google service account
	// JSON. It is read at startup; its private_key never leaves the process.
	ServiceAccountPath string
	// ProjectID overrides the project_id from the service account file.
	ProjectID string
	// Endpoint overrides https://fcm.googleapis.com.
	Endpoint string
	// TokenURL overrides the token_uri from the service account file.
	TokenURL string
}

// Config is the full push configuration.
type Config struct {
	// Enabled is the operator kill switch (NEXUS_PUSH_ENABLED=false). When
	// false the dispatcher is not configured and queued rows stay pending.
	Enabled bool

	APNs APNsConfig
	FCM  FCMConfig

	// Workers is the number of concurrent dispatcher loops.
	Workers int
	// Batch is the maximum number of rows claimed per loop iteration.
	Batch int
	// Interval is the delay between dispatch iterations.
	Interval time.Duration
	// MaxAttempts bounds how often one notification is tried before it is dead.
	MaxAttempts int
	// SendTimeout bounds one provider HTTP request.
	SendTimeout time.Duration
	// StaleAfter is how long a row may stay in sending before it is requeued.
	StaleAfter time.Duration
	// BaseBackoff and MaxBackoff define exponential retry delays.
	BaseBackoff time.Duration
	MaxBackoff  time.Duration
	// Retention is how long sent/dead rows are kept for observation.
	Retention time.Duration
}

// DefaultConfig returns the built-in defaults; FromEnv starts from it.
func DefaultConfig() Config {
	return Config{
		Enabled:     true,
		Workers:     2,
		Batch:       50,
		Interval:    time.Second,
		MaxAttempts: 8,
		SendTimeout: 10 * time.Second,
		StaleAfter:  2 * time.Minute,
		BaseBackoff: 15 * time.Second,
		MaxBackoff:  30 * time.Minute,
		Retention:   30 * 24 * time.Hour,
	}
}

// FromEnv reads NEXUS_APNS_* and NEXUS_FCM_* plus the dispatcher knobs.
func FromEnv() Config {
	cfg := DefaultConfig()
	cfg.Enabled = envBool(envPushEnabled, true)

	cfg.APNs = APNsConfig{
		KeyPath:     strings.TrimSpace(os.Getenv(envAPNsKeyPath)),
		KeyID:       strings.TrimSpace(os.Getenv(envAPNsKeyID)),
		TeamID:      strings.TrimSpace(os.Getenv(envAPNsTeamID)),
		Topic:       strings.TrimSpace(os.Getenv(envAPNsTopic)),
		Environment: strings.ToLower(strings.TrimSpace(os.Getenv(envAPNsEnvironment))),
		Endpoint:    strings.TrimSpace(os.Getenv(envAPNsEndpoint)),
	}
	cfg.FCM = FCMConfig{
		ServiceAccountPath: strings.TrimSpace(os.Getenv(envFCMServiceAccount)),
		ProjectID:          strings.TrimSpace(os.Getenv(envFCMProjectID)),
		Endpoint:           strings.TrimRight(strings.TrimSpace(os.Getenv(envFCMEndpoint)), "/"),
		TokenURL:           strings.TrimSpace(os.Getenv(envFCMTokenURL)),
	}

	cfg.Workers = envInt(envPushWorkers, cfg.Workers)
	cfg.Batch = envInt(envPushBatch, cfg.Batch)
	cfg.MaxAttempts = envInt(envPushMaxAttempts, cfg.MaxAttempts)
	cfg.Interval = envDuration(envPushInterval, cfg.Interval)
	cfg.SendTimeout = envDuration(envPushTimeout, cfg.SendTimeout)
	cfg.StaleAfter = envDuration(envPushStaleAfter, cfg.StaleAfter)
	cfg.BaseBackoff = envDuration(envPushBaseBackoff, cfg.BaseBackoff)
	cfg.MaxBackoff = envDuration(envPushMaxBackoff, cfg.MaxBackoff)
	cfg.Retention = envDuration(envPushRetention, cfg.Retention)
	return cfg
}

// BuildProviders builds every provider whose configuration is complete and
// logs the ones that are disabled. It returns an empty map when nothing is
// configured; that is a valid idle state, not an error (see Dispatcher). A
// partially configured provider is an error: a typo in one variable must not
// silently disable delivery.
func BuildProviders(cfg Config, log *slog.Logger) (map[string]Provider, error) {
	if log == nil {
		log = slog.Default()
	}
	providers := make(map[string]Provider, 2)

	if !cfg.Enabled {
		log.Info("push delivery disabled by NEXUS_PUSH_ENABLED=false; queued notifications will not be sent")
		return providers, nil
	}

	apns, err := NewAPNs(cfg.APNs)
	switch {
	case errors.Is(err, ErrNotConfigured):
		log.Info("APNs push disabled: no credentials configured",
			"hint", "set NEXUS_APNS_KEY_PATH, NEXUS_APNS_KEY_ID, NEXUS_APNS_TEAM_ID, NEXUS_APNS_TOPIC and NEXUS_APNS_ENVIRONMENT")
	case err != nil:
		return nil, err
	default:
		providers[apns.Name()] = apns
		log.Info("APNs push enabled", "environment", cfg.APNs.Environment, "topic", cfg.APNs.Topic)
	}

	fcm, err := NewFCM(cfg.FCM)
	switch {
	case errors.Is(err, ErrNotConfigured):
		log.Info("FCM push disabled: no credentials configured",
			"hint", "set NEXUS_FCM_SERVICE_ACCOUNT to the service account JSON path")
	case err != nil:
		return nil, err
	default:
		providers[fcm.Name()] = fcm
		log.Info("FCM push enabled", "project", fcm.ProjectID())
	}

	if len(providers) == 0 {
		log.Warn("push delivery disabled: no provider configured; notifications will be queued and stay pending")
	}
	return providers, nil
}

// NewFromConfig is the one-call wiring for cmd/nexus-mvp: build providers from
// the environment and return a dispatcher that can be started with Run.
func NewFromConfig(cfg Config, queue Queue, log *slog.Logger) (*Dispatcher, error) {
	providers, err := BuildProviders(cfg, log)
	if err != nil {
		return nil, err
	}
	d := NewDispatcher(queue, providers, log)
	d.workers = cfg.Workers
	d.batch = cfg.Batch
	d.interval = clampDuration(cfg.Interval, d.interval)
	d.maxAttempts = cfg.MaxAttempts
	d.sendTimeout = clampDuration(cfg.SendTimeout, d.sendTimeout)
	d.staleAfter = clampDuration(cfg.StaleAfter, d.staleAfter)
	d.baseBackoff = clampDuration(cfg.BaseBackoff, d.baseBackoff)
	d.maxBackoff = clampDuration(cfg.MaxBackoff, d.maxBackoff)
	d.retention = clampDuration(cfg.Retention, d.retention)
	if d.maxAttempts <= 0 {
		d.maxAttempts = 8
	}
	if d.workers <= 0 {
		d.workers = 1
	}
	if d.batch <= 0 {
		d.batch = 50
	}
	return d, nil
}

func envBool(key string, def bool) bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv(key)))
	switch v {
	case "":
		return def
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	default:
		return def
	}
}

func envInt(key string, def int) int {
	n, err := strconv.Atoi(strings.TrimSpace(os.Getenv(key)))
	if err != nil || n <= 0 {
		return def
	}
	return n
}

func envDuration(key string, def time.Duration) time.Duration {
	d, err := time.ParseDuration(strings.TrimSpace(os.Getenv(key)))
	if err != nil || d <= 0 {
		return def
	}
	return d
}

// String returns a configuration summary with no secrets, for startup logs.
func (c Config) String() string {
	return fmt.Sprintf("push{enabled=%t apns=%t fcm=%t workers=%d batch=%d maxAttempts=%d}",
		c.Enabled, c.APNs.Environment != "" && c.APNs.KeyPath != "",
		c.FCM.ServiceAccountPath != "", c.Workers, c.Batch, c.MaxAttempts)
}
