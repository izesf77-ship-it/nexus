package push

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
)

// APNs endpoints. Apple requires HTTP/2; Go's transport negotiates h2 via ALPN
// for https URLs (ForceAttemptHTTP2 is set explicitly so a custom TLS config
// cannot silently downgrade to HTTP/1.1).
const (
	apnsProductionHost = "https://api.push.apple.com"
	apnsSandboxHost    = "https://api.sandbox.push.apple.com"

	// apnsJWTRefresh keeps the provider token well inside Apple's one-hour
	// validity window without minting one per request.
	apnsJWTRefresh = 50 * time.Minute

	// apnsMaxResponseBody bounds what is read from Apple. The only useful
	// field is "reason"; the rest is ignored and never logged.
	apnsMaxResponseBody = 8 << 10
)

// APNs is the HTTP/2 token-based APNs provider (ES256 JWT from a .p8 key).
// It sends generic alerts for messages/missed calls and silent VoIP pushes for
// kind=call when the device registered a PushKit token.
type APNs struct {
	key         *ecdsa.PrivateKey
	keyID       string
	teamID      string
	topic       string
	environment string
	endpoint    string
	client      *http.Client

	mu        sync.Mutex
	jwt       string
	jwtIssued time.Time

	// now is overridable in tests to exercise JWT refresh.
	now func() time.Time
}

// NewAPNs validates the configuration and loads the .p8 key. It returns
// ErrNotConfigured when no APNs variable is set at all, and a descriptive
// error when the configuration is partial or malformed: a typo must fail
// startup, not silently disable notifications.
func NewAPNs(cfg APNsConfig) (*APNs, error) {
	if cfg.KeyPath == "" && cfg.KeyID == "" && cfg.TeamID == "" &&
		cfg.Topic == "" && cfg.Environment == "" {
		return nil, ErrNotConfigured
	}
	var missing []string
	if cfg.KeyPath == "" {
		missing = append(missing, envAPNsKeyPath)
	}
	if cfg.KeyID == "" {
		missing = append(missing, envAPNsKeyID)
	}
	if cfg.TeamID == "" {
		missing = append(missing, envAPNsTeamID)
	}
	if cfg.Topic == "" {
		missing = append(missing, envAPNsTopic)
	}
	if cfg.Environment == "" {
		missing = append(missing, envAPNsEnvironment+" (sandbox or production)")
	}
	if len(missing) > 0 {
		return nil, fmt.Errorf("push: APNs is partially configured; missing %s", strings.Join(missing, ", "))
	}
	if cfg.Environment != "sandbox" && cfg.Environment != "production" {
		return nil, fmt.Errorf("push: %s must be sandbox or production, got %q",
			envAPNsEnvironment, cfg.Environment)
	}

	key, err := loadECPrivateKey(cfg.KeyPath)
	if err != nil {
		return nil, err
	}

	endpoint := strings.TrimRight(cfg.Endpoint, "/")
	if endpoint == "" {
		if cfg.Environment == "sandbox" {
			endpoint = apnsSandboxHost
		} else {
			endpoint = apnsProductionHost
		}
	}

	return &APNs{
		key:         key,
		keyID:       cfg.KeyID,
		teamID:      cfg.TeamID,
		topic:       cfg.Topic,
		environment: cfg.Environment,
		endpoint:    endpoint,
		client: &http.Client{
			Timeout: 30 * time.Second,
			Transport: &http.Transport{
				ForceAttemptHTTP2:   true,
				MaxIdleConns:        8,
				MaxIdleConnsPerHost: 8,
				IdleConnTimeout:     90 * time.Second,
				TLSClientConfig:     &tls.Config{MinVersion: tls.VersionTLS12},
			},
		},
		now: time.Now,
	}, nil
}

// Name implements Provider.
func (a *APNs) Name() string { return "apns" }

// Environment returns "sandbox" or "production"; it is used in health output.
func (a *APNs) Environment() string { return a.environment }

// Send delivers one notification. The device token is only used in the request
// path; it is never put into an error or a log line.
func (a *APNs) Send(ctx context.Context, job Job) error {
	if job.Token == nil || job.Token.Provider != "apns" {
		return permanentError("apns", 0, "wrong_provider")
	}
	voip := job.Token.VoIP
	payload, err := job.APNsPayload(voip)
	if err != nil {
		return err
	}

	topic := a.topic
	pushType := "alert"
	if voip {
		topic = a.topic + ".voip"
		pushType = "voip"
	}

	auth, err := a.authorization()
	if err != nil {
		return err
	}

	url := a.endpoint + "/3/device/" + pathEscape(job.Token.Value)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		// Do not wrap the error: url.Error includes the token-bearing URL.
		return permanentError("apns", 0, "request_build_failed")
	}
	req.Header.Set("content-type", "application/json")
	req.Header.Set("authorization", "bearer "+auth)
	req.Header.Set("apns-topic", topic)
	req.Header.Set("apns-push-type", pushType)
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-id", uuid.NewString())

	resp, err := a.client.Do(req)
	if err != nil {
		// The transport error string contains the request URL, which contains
		// the device token. Reduce it to a code.
		if ctx.Err() != nil {
			return temporaryError("apns", 0, "timeout")
		}
		return temporaryError("apns", 0, "network")
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, apnsMaxResponseBody))

	switch {
	case resp.StatusCode == http.StatusOK:
		return nil

	case resp.StatusCode == http.StatusGone:
		// 410 Unregistered: the token was revoked or the app was uninstalled.
		return tokenInvalidError("apns", resp.StatusCode, reasonOr(body, "Unregistered"))

	case resp.StatusCode == http.StatusBadRequest:
		reason := reasonOr(body, "BadRequest")
		if reason == "Unregistered" {
			return tokenInvalidError("apns", resp.StatusCode, reason)
		}
		// BadDeviceToken also happens when the token belongs to the other
		// environment or the wrong bundle id. That is a configuration problem,
		// not proof the token is dead: keep it, mark this notification dead.
		return permanentError("apns", resp.StatusCode, reason)

	case resp.StatusCode == http.StatusForbidden:
		// InvalidProviderToken / bad team id / expired key. Configuration, not
		// per-device: permanent for this row, loud in logs via dispatcher.
		return permanentError("apns", resp.StatusCode, reasonOr(body, "Forbidden"))

	case resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500:
		return temporaryError("apns", resp.StatusCode, reasonOr(body, "TemporaryFailure"))

	default:
		return permanentError("apns", resp.StatusCode, reasonOr(body, "UnexpectedStatus"))
	}
}

// authorization returns a cached provider JWT, minting a new one when it is
// older than 50 minutes. Apple rejects tokens older than one hour.
func (a *APNs) authorization() (string, error) {
	a.mu.Lock()
	defer a.mu.Unlock()

	now := a.now()
	if a.jwt != "" && now.Sub(a.jwtIssued) < apnsJWTRefresh {
		return a.jwt, nil
	}
	claims := map[string]any{
		"iss": a.teamID,
		"iat": now.Unix(),
	}
	token, err := signES256(a.keyID, claims, a.key)
	if err != nil {
		// Signing is a local configuration problem; retrying cannot fix it.
		return "", permanentError("apns", 0, "jwt_sign_failed")
	}
	a.jwt = token
	a.jwtIssued = now
	return token, nil
}

// reasonOr extracts the "reason" from an APNs error body. Unknown/oversized
// values are replaced with a safe fallback so a strange body cannot end up in
// a log line or the database.
func reasonOr(body []byte, fallback string) string {
	var payload struct {
		Reason string `json:"reason"`
	}
	if err := json.Unmarshal(body, &payload); err != nil || payload.Reason == "" {
		return fallback
	}
	return safeCode(payload.Reason)
}
