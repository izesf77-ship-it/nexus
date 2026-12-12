package mvp

// Unit tests for the LiveKit access-token minting. They do not need a database:
// a token is a pure function of config, room, identity and time. The claims are
// decoded and the HMAC is verified with the secret, so the test proves the token
// is genuine rather than merely present.

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func decodeJWTPart(t *testing.T, raw string) map[string]any {
	t.Helper()
	data, err := base64.RawURLEncoding.DecodeString(raw)
	if err != nil {
		t.Fatalf("decode jwt part: %v", err)
	}
	var out map[string]any
	if err := json.Unmarshal(data, &out); err != nil {
		t.Fatalf("jwt part is not json: %v", err)
	}
	return out
}

// decodeTestJWT verifies the HS256 signature and returns header and claims.
func decodeTestJWT(t *testing.T, token, secret string) (map[string]any, map[string]any) {
	t.Helper()
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		t.Fatalf("token has %d parts, want 3", len(parts))
	}
	header := decodeJWTPart(t, parts[0])
	claims := decodeJWTPart(t, parts[1])
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(parts[0] + "." + parts[1]))
	want := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	if !hmac.Equal([]byte(want), []byte(parts[2])) {
		t.Fatal("jwt signature does not verify with the API secret")
	}
	return header, claims
}

func testLiveKitConfig() liveKitConfig {
	return liveKitConfig{
		key:    "lk_test_key",
		secret: strings.Repeat("s", 64),
		url:    "wss://livekit.example.test/livekit",
	}
}

func TestLiveKitTokenClaims(t *testing.T) {
	cfg := testLiveKitConfig()
	now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	const (
		room     = "01JCALLROOM000000000000000"
		deviceID = "01JDEVICE0000000000000000"
	)
	token, expiresAt, err := cfg.mintToken(room, deviceID, now)
	if err != nil {
		t.Fatalf("mint: %v", err)
	}
	header, claims := decodeTestJWT(t, token, cfg.secret)

	if header["alg"] != "HS256" || header["typ"] != "JWT" {
		t.Fatalf("header = %v, want HS256/JWT", header)
	}
	if claims["iss"] != cfg.key {
		t.Fatalf("iss = %v, want the API key", claims["iss"])
	}
	// sub is the device id, not the account id: two devices of one person must
	// be two distinguishable LiveKit participants.
	if claims["sub"] != deviceID {
		t.Fatalf("sub = %v, want device id %q", claims["sub"], deviceID)
	}
	iat := int64(claims["iat"].(float64))
	exp := int64(claims["exp"].(float64))
	nbf := int64(claims["nbf"].(float64))
	if want := now.Unix(); iat != want {
		t.Fatalf("iat = %d, want %d", iat, want)
	}
	// exp <= 10 minutes is the documented hard ceiling.
	if exp-iat > int64((10*time.Minute).Seconds()) || exp-iat <= 0 {
		t.Fatalf("lifetime = %ds, want 1..600", exp-iat)
	}
	if nbf > iat || iat-nbf > 60 {
		t.Fatalf("nbf = %d, iat = %d: not a small tolerated clock skew", nbf, iat)
	}
	if want := now.Add(liveKitTokenTTL); !expiresAt.Equal(want) {
		t.Fatalf("expiresAt = %v, want %v", expiresAt, want)
	}
	video, ok := claims["video"].(map[string]any)
	if !ok {
		t.Fatalf("video grant missing: %v", claims["video"])
	}
	if video["roomJoin"] != true {
		t.Fatalf("roomJoin = %v, want true", video["roomJoin"])
	}
	if video["room"] != room {
		t.Fatalf("room = %v, want %q", video["room"], room)
	}
	if video["canPublish"] != true || video["canSubscribe"] != true {
		t.Fatalf("publish/subscribe grants = %v/%v, want true/true",
			video["canPublish"], video["canSubscribe"])
	}
	// The secret itself must never be part of the token.
	if strings.Contains(token, cfg.secret) {
		t.Fatal("token contains the API secret")
	}
}

func TestLiveKitSessionShape(t *testing.T) {
	cfg := testLiveKitConfig()
	now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	session, err := newCallLiveKit(cfg, "01JCALLROOM000000000000000", "01JDEVICE0000000000000000", now)
	if err != nil {
		t.Fatalf("session: %v", err)
	}
	if session.URL != cfg.url || session.Room != "01JCALLROOM000000000000000" ||
		session.Identity != "01JDEVICE0000000000000000" {
		t.Fatalf("session = %+v", session)
	}
	if session.Token == "" {
		t.Fatal("empty token")
	}
	if want := now.Add(liveKitTokenTTL).UTC().Format(time.RFC3339); session.ExpiresAt != want {
		t.Fatalf("expires_at = %q, want %q", session.ExpiresAt, want)
	}
}

func TestLiveKitConfigFromEnv(t *testing.T) {
	// Fully configured.
	t.Setenv(liveKitENVKey, "key")
	t.Setenv(liveKitENVSecret, "secret")
	t.Setenv(liveKitENVURL, "wss://lk.example.test/")
	cfg, ok := liveKitFromEnv()
	if !ok {
		t.Fatal("complete configuration was reported as unavailable")
	}
	if cfg.url != "wss://lk.example.test" {
		t.Fatalf("url = %q, want trailing slash trimmed", cfg.url)
	}

	// Any missing piece makes calling unavailable instead of issuing a token
	// no client could use.
	for _, missing := range []string{liveKitENVKey, liveKitENVSecret, liveKitENVURL} {
		t.Setenv(missing, "")
		if _, ok := liveKitFromEnv(); ok {
			t.Fatalf("configuration without %s was accepted", missing)
		}
		t.Setenv(liveKitENVKey, "key")
		t.Setenv(liveKitENVSecret, "secret")
		t.Setenv(liveKitENVURL, "wss://lk.example.test")
	}
}

func TestMintTokenRequiresSecret(t *testing.T) {
	cfg := liveKitConfig{key: "key", url: "wss://lk.example.test"}
	if _, _, err := cfg.mintToken("room", "device", time.Now()); err == nil {
		t.Fatal("minted a token without a secret")
	}
}
