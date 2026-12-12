package push

import (
	"bytes"
	"context"
	"crypto/rsa"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	fcmDefaultHost    = "https://fcm.googleapis.com"
	fcmTokenURL       = "https://oauth2.googleapis.com/token"
	fcmScope          = "https://www.googleapis.com/auth/firebase.messaging"
	fcmMaxResponse    = 8 << 10
	fcmAssertionLife  = time.Hour
	fcmTokenCacheSkew = time.Minute
)

// serviceAccountFile is the subset of a Google service account JSON that the
// FCM HTTP v1 API needs. The private key stays in memory only.
type serviceAccountFile struct {
	Type         string `json:"type"`
	ProjectID    string `json:"project_id"`
	PrivateKeyID string `json:"private_key_id"`
	PrivateKey   string `json:"private_key"`
	ClientEmail  string `json:"client_email"`
	TokenURI     string `json:"token_uri"`
}

// FCM is the Firebase Cloud Messaging HTTP v1 provider. It exchanges a service
// account JWT (RS256) for an OAuth2 access token and sends data-only messages
// with android priority high. There is no notification block: the text never
// goes to Google, and the app builds the notification after fetching.
type FCM struct {
	projectID   string
	clientEmail string
	keyID       string
	privateKey  *rsa.PrivateKey
	tokenURL    string
	endpoint    string
	client      *http.Client

	mu           sync.Mutex
	cachedToken  string
	cachedExpiry time.Time

	// now is overridable in tests to exercise token expiry.
	now func() time.Time
}

// NewFCM validates the configuration and loads the service account. It returns
// ErrNotConfigured when no FCM variable is set at all, and a descriptive error
// when the configuration is partial or the file is unreadable.
func NewFCM(cfg FCMConfig) (*FCM, error) {
	if cfg.ServiceAccountPath == "" && cfg.ProjectID == "" &&
		cfg.Endpoint == "" && cfg.TokenURL == "" {
		return nil, ErrNotConfigured
	}
	if cfg.ServiceAccountPath == "" {
		return nil, fmt.Errorf("push: FCM is partially configured; missing %s", envFCMServiceAccount)
	}

	raw, err := os.ReadFile(cfg.ServiceAccountPath)
	if err != nil {
		return nil, fmt.Errorf("push: read FCM service account: %w", err)
	}
	var sa serviceAccountFile
	if err := json.Unmarshal(raw, &sa); err != nil {
		return nil, fmt.Errorf("push: FCM service account is not valid JSON: %w", err)
	}
	if sa.Type != "" && sa.Type != "service_account" {
		return nil, fmt.Errorf("push: FCM service account has type %q, want service_account", sa.Type)
	}
	projectID := cfg.ProjectID
	if projectID == "" {
		projectID = sa.ProjectID
	}
	if projectID == "" {
		return nil, fmt.Errorf("push: FCM project id is missing; set %s or project_id in the JSON", envFCMProjectID)
	}
	if sa.ClientEmail == "" {
		return nil, fmt.Errorf("push: FCM service account is missing client_email")
	}
	if sa.PrivateKey == "" {
		return nil, fmt.Errorf("push: FCM service account is missing private_key")
	}
	key, err := loadRSAPrivateKey([]byte(sa.PrivateKey))
	if err != nil {
		return nil, err
	}

	tokenURL := cfg.TokenURL
	if tokenURL == "" {
		tokenURL = sa.TokenURI
	}
	if tokenURL == "" {
		tokenURL = fcmTokenURL
	}
	endpoint := strings.TrimRight(cfg.Endpoint, "/")
	if endpoint == "" {
		endpoint = fcmDefaultHost
	}

	return &FCM{
		projectID:   projectID,
		clientEmail: sa.ClientEmail,
		keyID:       sa.PrivateKeyID,
		privateKey:  key,
		tokenURL:    tokenURL,
		endpoint:    endpoint,
		client:      &http.Client{Timeout: 30 * time.Second},
		now:         time.Now,
	}, nil
}

// Name implements Provider.
func (f *FCM) Name() string { return "fcm" }

// ProjectID is safe metadata for health output and logs.
func (f *FCM) ProjectID() string { return f.projectID }

// Send delivers one data-only FCM message.
func (f *FCM) Send(ctx context.Context, job Job) error {
	if job.Token == nil || job.Token.Provider != "fcm" {
		return permanentError("fcm", 0, "wrong_provider")
	}
	if err := validatePayload(job.Notification); err != nil {
		return permanentError("fcm", 0, "payload_rejected")
	}

	access, err := f.accessToken(ctx)
	if err != nil {
		return err
	}

	message := map[string]any{
		"message": map[string]any{
			"token": job.Token.Value,
			"data":  job.FCMDataValues(),
			// Data-only messages are delayed by Doze unless priority is high;
			// a message notification is worth waking the device for.
			"android": map[string]any{"priority": "high"},
		},
	}
	body, err := json.Marshal(message)
	if err != nil {
		return permanentError("fcm", 0, "payload_encode_failed")
	}

	url := f.endpoint + "/v1/projects/" + pathEscape(f.projectID) + "/messages:send"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return permanentError("fcm", 0, "request_build_failed")
	}
	req.Header.Set("content-type", "application/json")
	req.Header.Set("authorization", "Bearer "+access)

	resp, err := f.client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return temporaryError("fcm", 0, "timeout")
		}
		return temporaryError("fcm", 0, "network")
	}
	defer resp.Body.Close()
	respBody, _ := io.ReadAll(io.LimitReader(resp.Body, fcmMaxResponse))

	if resp.StatusCode == http.StatusOK {
		return nil
	}
	return f.classifySendError(resp.StatusCode, respBody)
}

// classifySendError maps an FCM error response to the dispatcher's vocabulary.
// The response body is parsed for a code only; it is never logged verbatim.
func (f *FCM) classifySendError(status int, body []byte) error {
	codes, apiStatus := fcmErrorCodes(body)
	code := "http_" + strconv.Itoa(status)
	if len(codes) > 0 {
		code = codes[0]
	} else if apiStatus != "" {
		code = apiStatus
	}

	for _, c := range codes {
		if strings.EqualFold(c, "UNREGISTERED") {
			// The token is gone: uninstalled app, cleared data or a stale token.
			return tokenInvalidError("fcm", status, c)
		}
	}

	switch status {
	case http.StatusUnauthorized:
		// The OAuth token was rejected (revoked/expired). Drop the cache so the
		// next attempt mints a fresh one; do not give up.
		f.mu.Lock()
		f.cachedToken = ""
		f.cachedExpiry = time.Time{}
		f.mu.Unlock()
		return temporaryError("fcm", status, "unauthenticated")
	case http.StatusForbidden:
		return permanentError("fcm", status, "permission_denied")
	case http.StatusTooManyRequests:
		return temporaryError("fcm", status, "rate_limited")
	case http.StatusBadRequest, http.StatusNotFound:
		// 400/404 without UNREGISTERED is almost always a malformed message or
		// a wrong project id: retrying the same request cannot help.
		return permanentError("fcm", status, code)
	}
	if status >= 500 {
		return temporaryError("fcm", status, code)
	}
	return permanentError("fcm", status, code)
}

// fcmErrorCodes extracts the UNREGISTERED-style error codes and the Google
// status string from an error body, tolerating both known shapes:
//
//	{"error":{"status":"NOT_FOUND","details":[{"errorCode":"UNREGISTERED"}]}}
//	{"error":{"code":404,"status":"NOT_FOUND","message":"Requested entity..."}}
func fcmErrorCodes(body []byte) (codes []string, apiStatus string) {
	var parsed struct {
		Error struct {
			Status  string `json:"status"`
			Details []struct {
				ErrorCode string `json:"errorCode"`
			} `json:"details"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return nil, ""
	}
	if parsed.Error.Status != "" {
		apiStatus = safeCode(parsed.Error.Status)
	}
	for _, d := range parsed.Error.Details {
		if d.ErrorCode != "" {
			codes = append(codes, safeCode(d.ErrorCode))
		}
	}
	return codes, apiStatus
}

// accessToken returns a cached OAuth2 access token, exchanging the signed
// service-account assertion for a new one when the cache is empty or near
// expiry. Holding the mutex across the exchange serialises refreshes; there is
// at most one per hour and a few dispatcher workers, so that is fine.
func (f *FCM) accessToken(ctx context.Context) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()

	now := f.now()
	if f.cachedToken != "" && now.Before(f.cachedExpiry) {
		return f.cachedToken, nil
	}
	token, expiry, err := f.exchange(ctx)
	if err != nil {
		return "", err
	}
	f.cachedToken = token
	f.cachedExpiry = expiry
	return token, nil
}

// exchange performs the RFC 7523 JWT-bearer token exchange against Google's
// OAuth2 endpoint.
func (f *FCM) exchange(ctx context.Context) (string, time.Time, error) {
	now := f.now()
	claims := map[string]any{
		"iss":   f.clientEmail,
		"scope": fcmScope,
		"aud":   f.tokenURL,
		"iat":   now.Unix(),
		"exp":   now.Add(fcmAssertionLife).Unix(),
	}
	assertion, err := signRS256(f.keyID, claims, f.privateKey)
	if err != nil {
		return "", time.Time{}, permanentError("fcm", 0, "oauth_sign_failed")
	}

	form := url.Values{
		"grant_type": {"urn:ietf:params:oauth:grant-type:jwt-bearer"},
		"assertion":  {assertion},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, f.tokenURL,
		strings.NewReader(form.Encode()))
	if err != nil {
		return "", time.Time{}, permanentError("fcm", 0, "oauth_request_build_failed")
	}
	req.Header.Set("content-type", "application/x-www-form-urlencoded")

	resp, err := f.client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return "", time.Time{}, temporaryError("fcm", 0, "oauth_timeout")
		}
		return "", time.Time{}, temporaryError("fcm", 0, "oauth_network")
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, fcmMaxResponse))

	if resp.StatusCode != http.StatusOK {
		// invalid_grant/invalid_scope mean the service account is wrong; 5xx
		// is Google being temporarily unavailable.
		if resp.StatusCode >= 500 || resp.StatusCode == http.StatusTooManyRequests {
			return "", time.Time{}, temporaryError("fcm", resp.StatusCode, "oauth_unavailable")
		}
		return "", time.Time{}, permanentError("fcm", resp.StatusCode, "oauth_rejected")
	}

	var tok struct {
		AccessToken string `json:"access_token"`
		ExpiresIn   int64  `json:"expires_in"`
		TokenType   string `json:"token_type"`
	}
	if err := json.Unmarshal(raw, &tok); err != nil || tok.AccessToken == "" {
		return "", time.Time{}, permanentError("fcm", resp.StatusCode, "oauth_malformed_response")
	}
	lifetime := time.Duration(tok.ExpiresIn) * time.Second
	if lifetime <= 0 {
		lifetime = fcmAssertionLife
	}
	expiry := now.Add(lifetime - fcmTokenCacheSkew)
	if !expiry.After(now) {
		expiry = now.Add(lifetime / 2)
	}
	return tok.AccessToken, expiry, nil
}
