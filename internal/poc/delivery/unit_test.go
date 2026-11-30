package delivery

import (
	"strings"
	"testing"
	"time"
)

func TestULIDFormatAndOrdering(t *testing.T) {
	base := time.UnixMilli(1_700_000_000_000)
	a := NewULIDAt(base)
	b := NewULIDAt(base.Add(time.Millisecond))
	if len(a) != 26 || len(b) != 26 {
		t.Fatalf("lengths = %d, %d", len(a), len(b))
	}
	if !ValidULID(a) || !ValidULID(b) {
		t.Fatalf("generated ids are not valid ULIDs: %s %s", a, b)
	}
	if !(a < b) {
		t.Fatalf("ULID is not time-sortable: %s !< %s", a, b)
	}
	if a == NewULIDAt(base) {
		t.Fatal("random part did not change between calls")
	}
	if ValidULID(strings.ToLower(a)) {
		t.Fatal("lowercase ULID must be rejected")
	}
}

func TestTokenRoundTripAndTampering(t *testing.T) {
	secret := []byte("s3cr3t")
	tok := IssueToken(secret, "01J8Z9K3M4N5P6Q7R8S9T0V1W2", "01J8Z9K3M4N5P6Q7R8S9T0V1W3", time.Hour)
	claims, err := ParseToken(secret, tok)
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	if claims.UserID != "01J8Z9K3M4N5P6Q7R8S9T0V1W2" || claims.DeviceID != "01J8Z9K3M4N5P6Q7R8S9T0V1W3" {
		t.Fatalf("claims = %+v", claims)
	}

	if _, err := ParseToken([]byte("other"), tok); err == nil {
		t.Fatal("token accepted with a different secret")
	}
	if _, err := ParseToken(secret, tok+"x"); err == nil {
		t.Fatal("tampered signature accepted")
	}

	expired := IssueToken(secret, "u", "d", -time.Minute)
	if _, err := ParseToken(secret, expired); err == nil {
		t.Fatal("expired token accepted")
	}
}

func TestDetectGap(t *testing.T) {
	if DetectGap(5, 5) {
		t.Fatal("same seq reported as gap")
	}
	if !DetectGap(5, 7) {
		t.Fatal("jump 5->7 not detected")
	}
	if DetectGap(5, 4) {
		t.Fatal("older seq reported as gap")
	}
}

func TestBackoffIsBounded(t *testing.T) {
	if got := backoff(0); got != 100*time.Millisecond {
		t.Fatalf("backoff(0) = %v", got)
	}
	if got := backoff(100); got > 30*time.Second {
		t.Fatalf("backoff(100) = %v, want <= 30s", got)
	}
	if backoff(3) <= backoff(1) {
		t.Fatal("backoff must grow")
	}
}

func TestNormalizeToken(t *testing.T) {
	if v, ok := NormalizeToken("Bearer abc"); !ok || v != "abc" {
		t.Fatalf("bearer = %q %v", v, ok)
	}
	if v, ok := NormalizeToken("abc"); !ok || v != "abc" {
		t.Fatalf("raw = %q %v", v, ok)
	}
	if _, ok := NormalizeToken(""); ok {
		t.Fatal("empty token accepted")
	}
}
