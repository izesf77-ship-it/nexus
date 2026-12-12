package push

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// --- fixtures --------------------------------------------------------------

func writeP8(t *testing.T) (*ecdsa.PrivateKey, string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "AuthKey_TEST12345.p8")
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	return key, path
}

type apnsCapture struct {
	proto       int
	method      string
	path        string
	auth        string
	topic       string
	pushType    string
	priority    string
	apnsID      string
	contentType string
	body        []byte
}

// newAPNSTestServer starts a real TLS server with HTTP/2 enabled and points a
// provider at it. This exercises the same HTTP/2 code path production uses;
// only DNS/TLS trust are local. No Apple credentials and no real network.
func newAPNSTestServer(t *testing.T, captures chan<- apnsCapture, status int, respBody string) (*APNs, *ecdsa.PrivateKey) {
	t.Helper()
	key, keyPath := writeP8(t)
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if captures != nil {
			captures <- apnsCapture{
				proto:       r.ProtoMajor,
				method:      r.Method,
				path:        r.URL.Path,
				auth:        r.Header.Get("authorization"),
				topic:       r.Header.Get("apns-topic"),
				pushType:    r.Header.Get("apns-push-type"),
				priority:    r.Header.Get("apns-priority"),
				apnsID:      r.Header.Get("apns-id"),
				contentType: r.Header.Get("content-type"),
				body:        body,
			}
		}
		if status != 0 {
			w.WriteHeader(status)
			_, _ = io.WriteString(w, respBody)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	t.Cleanup(srv.Close)

	prov, err := NewAPNs(APNsConfig{
		KeyPath:     keyPath,
		KeyID:       "KEYID12345",
		TeamID:      "TEAMID1234",
		Topic:       "com.nexus.messenger",
		Environment: "sandbox",
		Endpoint:    srv.URL,
	})
	if err != nil {
		t.Fatalf("NewAPNs: %v", err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	prov.client = &http.Client{
		Transport: &http.Transport{
			ForceAttemptHTTP2: true,
			TLSClientConfig:   &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12},
		},
		Timeout: 10 * time.Second,
	}
	return prov, key
}

func apnsJob(kind Kind, token string, voip bool) Job {
	n := Notification{UserID: "user-01", DeviceID: "device-01", Kind: kind, ChatID: "chat-01"}
	switch kind {
	case KindMessage:
		n.MessageID = "msg-01"
	default:
		n.CallID = "call-01"
	}
	return Job{
		ID: 1, Attempts: 1, Notification: n,
		Token: &Token{Provider: "apns", Value: token, Environment: "sandbox", VoIP: voip},
	}
}

const testDeviceToken = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"

// --- tests -----------------------------------------------------------------

func TestAPNsSendsHTTP2AlertWithES256JWT(t *testing.T) {
	captures := make(chan apnsCapture, 1)
	prov, signingKey := newAPNSTestServer(t, captures, 0, "")
	if err := prov.Send(context.Background(), apnsJob(KindMessage, testDeviceToken, false)); err != nil {
		t.Fatalf("Send: %v", err)
	}
	cap := <-captures

	if cap.proto != 2 {
		t.Errorf("request protocol = HTTP/%d, want HTTP/2", cap.proto)
	}
	if cap.method != http.MethodPost {
		t.Errorf("method = %s", cap.method)
	}
	if want := "/3/device/" + testDeviceToken; cap.path != want {
		t.Errorf("path = %q, want %q", cap.path, want)
	}
	if cap.topic != "com.nexus.messenger" {
		t.Errorf("apns-topic = %q", cap.topic)
	}
	if cap.pushType != "alert" {
		t.Errorf("apns-push-type = %q, want alert", cap.pushType)
	}
	if cap.priority != "10" {
		t.Errorf("apns-priority = %q, want 10", cap.priority)
	}
	if cap.apnsID == "" || cap.contentType != "application/json" {
		t.Errorf("headers incomplete: id=%q content-type=%q", cap.apnsID, cap.contentType)
	}

	// The Authorization header must be a valid ES256 JWT signed by the .p8 key.
	scheme, jwt, ok := strings.Cut(cap.auth, " ")
	if !ok || strings.ToLower(scheme) != "bearer" {
		t.Fatalf("authorization header = %q", cap.auth)
	}
	header, claims, err := parseES256JWT(jwt, &signingKey.PublicKey)
	if err != nil {
		t.Fatalf("APNs JWT does not verify: %v", err)
	}
	if header["alg"] != "ES256" || header["kid"] != "KEYID12345" {
		t.Errorf("JWT header = %#v", header)
	}
	if claims["iss"] != "TEAMID1234" {
		t.Errorf("JWT iss = %v, want TEAMID1234", claims["iss"])
	}
	iat, ok := claims["iat"].(float64)
	if !ok || iat <= 0 {
		t.Errorf("JWT iat = %v", claims["iat"])
	}

	// ADR-0009: generic alert + opaque ids only.
	var body map[string]any
	if err := json.Unmarshal(cap.body, &body); err != nil {
		t.Fatalf("body is not JSON: %v", err)
	}
	assertKeySet(t, "APNs wire payload", body, []string{"aps", "chat_id", "kind", "message_id"})
	aps := body["aps"].(map[string]any)
	alert := aps["alert"].(map[string]any)
	if alert["body"] != "New message" || alert["title"] != "NEXUS" {
		t.Errorf("alert = %#v", alert)
	}
	assertNoContentKeys(t, cap.body)
}

func TestAPNsVoIPUsesVoIPTopicAndSilentPayload(t *testing.T) {
	captures := make(chan apnsCapture, 1)
	prov, _ := newAPNSTestServer(t, captures, 0, "")
	if err := prov.Send(context.Background(), apnsJob(KindCall, testDeviceToken, true)); err != nil {
		t.Fatalf("Send: %v", err)
	}
	cap := <-captures
	if cap.topic != "com.nexus.messenger.voip" {
		t.Errorf("apns-topic = %q, want .voip topic", cap.topic)
	}
	if cap.pushType != "voip" {
		t.Errorf("apns-push-type = %q, want voip", cap.pushType)
	}
	var body map[string]any
	if err := json.Unmarshal(cap.body, &body); err != nil {
		t.Fatal(err)
	}
	aps := body["aps"].(map[string]any)
	if _, ok := aps["alert"]; ok {
		t.Error("VoIP push must not carry an alert")
	}
	if body["kind"] != "call" || body["call_id"] != "call-01" || body["chat_id"] != "chat-01" {
		t.Errorf("custom keys = %#v", body)
	}
}

// TestAPNsErrorClassification pins the provider -> dispatcher error vocabulary.
func TestAPNsErrorClassification(t *testing.T) {
	cases := []struct {
		name        string
		status      int
		body        string
		wantInvalid bool // ErrTokenInvalid -> token deletion
		wantPerm    bool // no retry, but token kept
	}{
		{"410 unregistered", 410, `{"reason":"Unregistered"}`, true, true},
		{"400 unregistered", 400, `{"reason":"Unregistered"}`, true, true},
		{"400 bad device token", 400, `{"reason":"BadDeviceToken"}`, false, true},
		{"400 device token not for topic", 400, `{"reason":"DeviceTokenNotForTopic"}`, false, true},
		{"403 invalid provider token", 403, `{"reason":"InvalidProviderToken"}`, false, true},
		{"429 too many requests", 429, `{"reason":"TooManyRequests"}`, false, false},
		{"503 unavailable", 503, ``, false, false},
		{"500 internal", 500, `{"reason":"InternalServerError"}`, false, false},
		{"400 garbage body", 400, `not json`, false, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			prov, _ := newAPNSTestServer(t, nil, tc.status, tc.body)
			err := prov.Send(context.Background(), apnsJob(KindMessage, testDeviceToken, false))
			if err == nil {
				t.Fatalf("status %d accepted as success", tc.status)
			}
			if got := errors.Is(err, ErrTokenInvalid); got != tc.wantInvalid {
				t.Errorf("ErrTokenInvalid = %v, want %v (err=%v)", got, tc.wantInvalid, err)
			}
			if got := IsPermanent(err); got != tc.wantPerm {
				t.Errorf("IsPermanent = %v, want %v (err=%v)", got, tc.wantPerm, err)
			}
			if strings.Contains(err.Error(), testDeviceToken) {
				t.Errorf("error leaks the device token: %v", err)
			}
		})
	}
}

func TestAPNsSuccess(t *testing.T) {
	prov, _ := newAPNSTestServer(t, nil, 0, "")
	if err := prov.Send(context.Background(), apnsJob(KindMessage, testDeviceToken, false)); err != nil {
		t.Fatalf("Send: %v", err)
	}
}

// TestAPNsRefreshesJWT keeps the provider token well inside Apple's 1h window.
func TestAPNsRefreshesJWT(t *testing.T) {
	captures := make(chan apnsCapture, 2)
	prov, signingKey := newAPNSTestServer(t, captures, 0, "")
	now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	prov.now = func() time.Time { return now }

	if err := prov.Send(context.Background(), apnsJob(KindMessage, testDeviceToken, false)); err != nil {
		t.Fatal(err)
	}
	now = now.Add(51 * time.Minute)
	if err := prov.Send(context.Background(), apnsJob(KindMessage, testDeviceToken, false)); err != nil {
		t.Fatal(err)
	}
	first := <-captures
	second := <-captures
	if first.auth == second.auth {
		t.Fatal("provider token was not refreshed after 50 minutes")
	}
	for _, cap := range []apnsCapture{first, second} {
		_, jwt, _ := strings.Cut(cap.auth, " ")
		if _, _, err := parseES256JWT(jwt, &signingKey.PublicKey); err != nil {
			t.Fatalf("refreshed JWT invalid: %v", err)
		}
	}
}

func TestNewAPNsConfigValidation(t *testing.T) {
	_, goodPath := writeP8(t)

	if _, err := NewAPNs(APNsConfig{}); !errors.Is(err, ErrNotConfigured) {
		t.Fatalf("empty config err = %v, want ErrNotConfigured", err)
	}

	_, err := NewAPNs(APNsConfig{KeyPath: goodPath, KeyID: "k", TeamID: "t"})
	if err == nil {
		t.Fatal("partial config accepted")
	}
	for _, want := range []string{envAPNsTopic, envAPNsEnvironment} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error %q does not mention %s", err, want)
		}
	}

	_, err = NewAPNs(APNsConfig{
		KeyPath: goodPath, KeyID: "KEYID12345", TeamID: "TEAMID1234",
		Topic: "com.nexus.messenger", Environment: "staging",
	})
	if err == nil || !strings.Contains(err.Error(), "sandbox or production") {
		t.Fatalf("bad environment err = %v", err)
	}

	_, err = NewAPNs(APNsConfig{
		KeyPath: filepath.Join(t.TempDir(), "missing.p8"), KeyID: "KEYID12345",
		TeamID: "TEAMID1234", Topic: "com.nexus.messenger", Environment: "sandbox",
	})
	if err == nil {
		t.Fatal("missing key file accepted")
	}

	// An RSA key in the .p8 slot must be rejected: APNs needs ES256.
	rsaKey, rsaErr := rsa.GenerateKey(rand.Reader, 2048)
	if rsaErr != nil {
		t.Fatal(rsaErr)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(rsaKey)
	rsaPath := filepath.Join(t.TempDir(), "rsa.p8")
	if err := os.WriteFile(rsaPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	_, err = NewAPNs(APNsConfig{
		KeyPath: rsaPath, KeyID: "KEYID12345", TeamID: "TEAMID1234",
		Topic: "com.nexus.messenger", Environment: "sandbox",
	})
	if err == nil || !strings.Contains(err.Error(), "P-256") {
		t.Fatalf("RSA key err = %v", err)
	}

	prov, err := NewAPNs(APNsConfig{
		KeyPath: goodPath, KeyID: "KEYID12345", TeamID: "TEAMID1234",
		Topic: "com.nexus.messenger", Environment: "production",
	})
	if err != nil {
		t.Fatalf("valid config: %v", err)
	}
	if prov.Name() != "apns" || prov.Environment() != "production" {
		t.Errorf("provider name=%q environment=%q", prov.Name(), prov.Environment())
	}
}

// TestAPNsNetworkErrorHidesURL ensures the URL with the device token never
// appears in an error, because error strings end up in logs.
func TestAPNsNetworkErrorHidesURL(t *testing.T) {
	_, keyPath := writeP8(t)
	prov, err := NewAPNs(APNsConfig{
		KeyPath: keyPath, KeyID: "KEYID12345", TeamID: "TEAMID1234",
		Topic: "com.nexus.messenger", Environment: "sandbox",
		Endpoint: "http://127.0.0.1:1",
	})
	if err != nil {
		t.Fatal(err)
	}
	err = prov.Send(context.Background(), apnsJob(KindMessage, testDeviceToken, false))
	if err == nil {
		t.Fatal("expected network failure")
	}
	if strings.Contains(err.Error(), testDeviceToken) {
		t.Fatalf("error leaks token: %v", err)
	}
	if IsPermanent(err) {
		t.Errorf("network failure reported as permanent: %v", err)
	}
}

func TestAPNsWrongProviderToken(t *testing.T) {
	prov, _ := newAPNSTestServer(t, nil, 0, "")
	job := apnsJob(KindMessage, testDeviceToken, false)
	job.Token.Provider = "fcm"
	if err := prov.Send(context.Background(), job); !IsPermanent(err) {
		t.Fatalf("wrong provider err = %v, want permanent", err)
	}
}
