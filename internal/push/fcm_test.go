package push

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// --- fixtures --------------------------------------------------------------

type fcmCapture struct {
	path string
	auth string
	body []byte
}

// fcmFixture is a fake Google: a token endpoint that verifies the RS256
// service-account assertion and a messaging endpoint that captures the V1 send
// request. No real network and no Google credentials are involved.
type fcmFixture struct {
	provider     *FCM
	tokenCapture chan url.Values
	sendCapture  chan fcmCapture

	tokenCalls atomic.Int64
	sendStatus atomic.Int64
	sendBody   atomic.Value // string
}

func newFCMFixture(t *testing.T) *fcmFixture {
	t.Helper()
	signingKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}

	f := &fcmFixture{
		tokenCapture: make(chan url.Values, 8),
		sendCapture:  make(chan fcmCapture, 8),
	}
	f.sendStatus.Store(http.StatusOK)
	f.sendBody.Store("")

	// expectedAud is filled in once the token server has a URL; the handler
	// only runs after the provider is built, so the read is safe.
	expectedAud := ""
	tokenSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := r.ParseForm(); err != nil {
			http.Error(w, "bad form", http.StatusBadRequest)
			return
		}
		f.tokenCalls.Add(1)
		form := r.PostForm
		f.tokenCapture <- form

		assertion := form.Get("assertion")
		if form.Get("grant_type") != "urn:ietf:params:oauth:grant-type:jwt-bearer" {
			http.Error(w, "bad grant", http.StatusBadRequest)
			return
		}
		claims, err := verifyRS256(assertion, &signingKey.PublicKey)
		if err != nil {
			http.Error(w, "bad assertion: "+err.Error(), http.StatusBadRequest)
			return
		}
		if claims["aud"] != expectedAud {
			http.Error(w, "bad audience", http.StatusBadRequest)
			return
		}
		if claims["scope"] != "https://www.googleapis.com/auth/firebase.messaging" {
			http.Error(w, "bad scope", http.StatusBadRequest)
			return
		}
		if claims["iss"] != "push-test@test-project.iam.gserviceaccount.com" {
			http.Error(w, "bad issuer", http.StatusBadRequest)
			return
		}
		w.Header().Set("content-type", "application/json")
		_, _ = io.WriteString(w, `{"access_token":"ya29.test-access-token","expires_in":3600,"token_type":"Bearer"}`)
	}))
	t.Cleanup(tokenSrv.Close)
	expectedAud = tokenSrv.URL + "/token"

	sendSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		f.sendCapture <- fcmCapture{path: r.URL.Path, auth: r.Header.Get("authorization"), body: body}
		w.Header().Set("content-type", "application/json")
		status := int(f.sendStatus.Load())
		w.WriteHeader(status)
		if status == http.StatusOK {
			_, _ = io.WriteString(w, `{"name":"projects/test-project/messages/1"}`)
		} else {
			_, _ = io.WriteString(w, f.sendBody.Load().(string))
		}
	}))
	t.Cleanup(sendSrv.Close)

	// Build the service account JSON after the token server exists: token_uri
	// must point at it.
	der, err := x509.MarshalPKCS8PrivateKey(signingKey)
	if err != nil {
		t.Fatal(err)
	}
	privatePEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	sa := map[string]any{
		"type":           "service_account",
		"project_id":     "test-project",
		"private_key_id": "test-key-id",
		"private_key":    string(privatePEM),
		"client_email":   "push-test@test-project.iam.gserviceaccount.com",
		"token_uri":      tokenSrv.URL + "/token",
	}
	raw, err := json.Marshal(sa)
	if err != nil {
		t.Fatal(err)
	}
	saPath := filepath.Join(t.TempDir(), "service-account.json")
	if err := os.WriteFile(saPath, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	prov, err := NewFCM(FCMConfig{ServiceAccountPath: saPath, Endpoint: sendSrv.URL})
	if err != nil {
		t.Fatalf("NewFCM: %v", err)
	}
	f.provider = prov
	return f
}

// verifyRS256 checks a JWT signature with the public key and returns its claims.
func verifyRS256(token string, pub *rsa.PublicKey) (map[string]any, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return nil, errors.New("malformed JWT")
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return nil, err
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(pub, crypto.SHA256, digest[:], sig); err != nil {
		return nil, err
	}
	claimsRaw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, err
	}
	var claims map[string]any
	if err := json.Unmarshal(claimsRaw, &claims); err != nil {
		return nil, err
	}
	return claims, nil
}

func fcmJob(token string) Job {
	return Job{
		ID: 1, Attempts: 1,
		Notification: Notification{
			UserID: "user-01", DeviceID: "device-01", Kind: KindMessage,
			ChatID: "chat-01", MessageID: "msg-01",
		},
		Token: &Token{Provider: "fcm", Value: token},
	}
}

// --- tests -----------------------------------------------------------------

func TestFCMSendsDataOnlyHighPriorityWithOAuth(t *testing.T) {
	f := newFCMFixture(t)
	if err := f.provider.Send(context.Background(), fcmJob("fcm-device-token-1234567890")); err != nil {
		t.Fatalf("Send: %v", err)
	}

	form := <-f.tokenCapture
	if form.Get("assertion") == "" {
		t.Fatal("OAuth2 assertion missing")
	}
	cap := <-f.sendCapture
	if cap.path != "/v1/projects/test-project/messages:send" {
		t.Errorf("path = %q", cap.path)
	}
	if cap.auth != "Bearer ya29.test-access-token" {
		t.Errorf("authorization = %q", cap.auth)
	}
	if f.tokenCalls.Load() != 1 {
		t.Errorf("token exchanges = %d, want 1", f.tokenCalls.Load())
	}

	var body struct {
		Message struct {
			Token   string            `json:"token"`
			Data    map[string]string `json:"data"`
			Android map[string]any    `json:"android"`
			Notif   json.RawMessage   `json:"notification"`
			APNS    json.RawMessage   `json:"apns"`
		} `json:"message"`
	}
	if err := json.Unmarshal(cap.body, &body); err != nil {
		t.Fatalf("request body: %v", err)
	}
	if body.Message.Token != "fcm-device-token-1234567890" {
		t.Errorf("message.token = %q", body.Message.Token)
	}
	if body.Message.Android["priority"] != "high" {
		t.Errorf("android = %#v, want priority high", body.Message.Android)
	}
	if len(body.Message.Notif) != 0 {
		t.Errorf("data-only message must not have notification block: %s", body.Message.Notif)
	}
	assertKeySet(t, "FCM data", toAnyMap(body.Message.Data), []string{"chat_id", "kind", "message_id"})
	if body.Message.Data["kind"] != "message" || body.Message.Data["message_id"] != "msg-01" {
		t.Errorf("data = %#v", body.Message.Data)
	}
	assertNoContentKeys(t, cap.body)
}

// TestFCMCachesOAuthToken asserts the service-account assertion is exchanged
// once and reused, not on every push.
func TestFCMCachesOAuthToken(t *testing.T) {
	f := newFCMFixture(t)
	for i := 0; i < 2; i++ {
		if err := f.provider.Send(context.Background(), fcmJob("fcm-device-token-1234567890")); err != nil {
			t.Fatalf("Send #%d: %v", i, err)
		}
		<-f.sendCapture
	}
	if f.tokenCalls.Load() != 1 {
		t.Errorf("token exchanges = %d, want 1 (cached)", f.tokenCalls.Load())
	}
}

func TestFCMRefreshesExpiredOAuthToken(t *testing.T) {
	f := newFCMFixture(t)
	now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	f.provider.now = func() time.Time { return now }

	if err := f.provider.Send(context.Background(), fcmJob("fcm-device-token-1234567890")); err != nil {
		t.Fatal(err)
	}
	<-f.sendCapture
	now = now.Add(2 * time.Hour)
	if err := f.provider.Send(context.Background(), fcmJob("fcm-device-token-1234567890")); err != nil {
		t.Fatal(err)
	}
	<-f.sendCapture
	if got := f.tokenCalls.Load(); got != 2 {
		t.Errorf("token exchanges = %d, want 2 after expiry", got)
	}
}

func TestFCMUnregisteredTokenIsInvalid(t *testing.T) {
	f := newFCMFixture(t)
	f.sendStatus.Store(http.StatusNotFound)
	f.sendBody.Store(`{"error":{"code":404,"status":"NOT_FOUND","details":[{"@type":"type.googleapis.com/google.firebase.fcm.v1.FcmError","errorCode":"UNREGISTERED"}]}}`)
	err := f.provider.Send(context.Background(), fcmJob("fcm-device-token-1234567890"))
	if !errors.Is(err, ErrTokenInvalid) {
		t.Fatalf("err = %v, want ErrTokenInvalid", err)
	}
	if !IsPermanent(err) {
		t.Errorf("unregistered token should be permanent")
	}
	if strings.Contains(err.Error(), "fcm-device-token") {
		t.Errorf("error leaks token: %v", err)
	}
}

func TestFCMErrorClassification(t *testing.T) {
	cases := []struct {
		name        string
		status      int
		body        string
		wantInvalid bool
		wantPerm    bool
	}{
		{
			name: "400 invalid argument", status: 400,
			body:     `{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"bad"}}`,
			wantPerm: true,
		},
		{
			name: "404 not found without unregistered", status: 404,
			body:     `{"error":{"code":404,"status":"NOT_FOUND","message":"not here"}}`,
			wantPerm: true,
		},
		{
			name: "429 rate limited", status: 429,
			body: `{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}`,
		},
		{
			name: "503 unavailable", status: 503,
			body: `{"error":{"code":503,"status":"UNAVAILABLE"}}`,
		},
		{
			name: "401 unauthenticated", status: 401,
			body: `{"error":{"code":401,"status":"UNAUTHENTICATED"}}`,
		},
		{
			name: "403 permission denied", status: 403,
			body:     `{"error":{"code":403,"status":"PERMISSION_DENIED"}}`,
			wantPerm: true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			f := newFCMFixture(t)
			f.sendStatus.Store(int64(tc.status))
			f.sendBody.Store(tc.body)
			err := f.provider.Send(context.Background(), fcmJob("fcm-device-token-1234567890"))
			if err == nil {
				t.Fatalf("status %d accepted as success", tc.status)
			}
			if got := errors.Is(err, ErrTokenInvalid); got != tc.wantInvalid {
				t.Errorf("ErrTokenInvalid = %v, want %v (err=%v)", got, tc.wantInvalid, err)
			}
			if got := IsPermanent(err); got != tc.wantPerm {
				t.Errorf("IsPermanent = %v, want %v (err=%v)", got, tc.wantPerm, err)
			}
			if strings.Contains(err.Error(), "fcm-device-token") {
				t.Errorf("error leaks token: %v", err)
			}
		})
	}
}

func TestNewFCMConfigValidation(t *testing.T) {
	if _, err := NewFCM(FCMConfig{}); !errors.Is(err, ErrNotConfigured) {
		t.Fatalf("empty config err = %v, want ErrNotConfigured", err)
	}
	if _, err := NewFCM(FCMConfig{ProjectID: "proj"}); err == nil ||
		!strings.Contains(err.Error(), envFCMServiceAccount) {
		t.Fatalf("partial config err = %v", err)
	}

	dir := t.TempDir()
	badJSON := filepath.Join(dir, "bad.json")
	_ = os.WriteFile(badJSON, []byte("{not json"), 0o600)
	if _, err := NewFCM(FCMConfig{ServiceAccountPath: badJSON}); err == nil {
		t.Fatal("invalid JSON service account accepted")
	}
	missingKey := filepath.Join(dir, "nokey.json")
	_ = os.WriteFile(missingKey, []byte(`{"type":"service_account","project_id":"p","client_email":"e@x"}`), 0o600)
	if _, err := NewFCM(FCMConfig{ServiceAccountPath: missingKey}); err == nil ||
		!strings.Contains(err.Error(), "private_key") {
		t.Fatalf("service account without key err = %v", err)
	}

	// Valid service account: project id comes from the file when not overridden.
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	okPath := filepath.Join(dir, "ok.json")
	payload, _ := json.Marshal(map[string]any{
		"type": "service_account", "project_id": "file-project",
		"private_key":  string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})),
		"client_email": "svc@file-project.iam.gserviceaccount.com",
	})
	_ = os.WriteFile(okPath, payload, 0o600)
	prov, err := NewFCM(FCMConfig{ServiceAccountPath: okPath})
	if err != nil {
		t.Fatalf("valid service account: %v", err)
	}
	if prov.Name() != "fcm" || prov.ProjectID() != "file-project" {
		t.Errorf("name=%q project=%q", prov.Name(), prov.ProjectID())
	}
}

func TestFCMTokenExchangeFailureIsSanitized(t *testing.T) {
	f := newFCMFixture(t)
	f.provider.tokenURL = "http://127.0.0.1:1/token"
	f.provider.cachedToken = ""
	err := f.provider.Send(context.Background(), fcmJob("fcm-device-token-1234567890"))
	if err == nil {
		t.Fatal("expected OAuth failure")
	}
	if strings.Contains(err.Error(), "fcm-device-token") {
		t.Errorf("error leaks token: %v", err)
	}
	if !strings.Contains(err.Error(), "oauth_network") {
		t.Errorf("err = %v, want oauth_network code", err)
	}
	if IsPermanent(err) {
		t.Errorf("OAuth network error should be retryable: %v", err)
	}
}

func TestFCMWrongProviderToken(t *testing.T) {
	f := newFCMFixture(t)
	job := fcmJob("fcm-device-token-1234567890")
	job.Token.Provider = "apns"
	if err := f.provider.Send(context.Background(), job); !IsPermanent(err) {
		t.Fatalf("wrong provider err = %v, want permanent", err)
	}
}

// TestFCMTokenRequestContainsNoDeviceToken guards a subtle leak: the OAuth
// assertion goes to Google, not the device token.
func TestFCMTokenRequestContainsNoDeviceToken(t *testing.T) {
	f := newFCMFixture(t)
	const token = "fcm-device-token-1234567890"
	if err := f.provider.Send(context.Background(), fcmJob(token)); err != nil {
		t.Fatal(err)
	}
	form := <-f.tokenCapture
	for _, values := range form {
		for _, v := range values {
			if strings.Contains(v, token) {
				t.Fatalf("OAuth assertion contains the device token")
			}
		}
	}
}
