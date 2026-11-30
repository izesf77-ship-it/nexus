package delivery

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"time"
)

// Claims identify the authenticated device. In production this is carried by
// the opaque access token described in PROTOCOL.md §4; the POC uses a compact
// HMAC token so the delivery path can be exercised without the auth module.
type Claims struct {
	UserID   string `json:"uid"`
	DeviceID string `json:"did"`
	Exp      int64  `json:"exp"`
}

var ErrUnauthorized = errors.New("unauthorized")

// IssueToken creates a signed token for the given device.
func IssueToken(secret []byte, userID, deviceID string, ttl time.Duration) string {
	payload, _ := json.Marshal(Claims{UserID: userID, DeviceID: deviceID, Exp: time.Now().Add(ttl).Unix()})
	body := base64.RawURLEncoding.EncodeToString(payload)
	sig := sign(secret, body)
	return body + "." + sig
}

// ParseToken verifies the signature and expiry.
func ParseToken(secret []byte, token string) (Claims, error) {
	body, sig, ok := strings.Cut(token, ".")
	if !ok {
		return Claims{}, ErrUnauthorized
	}
	if !hmac.Equal([]byte(sig), []byte(sign(secret, body))) {
		return Claims{}, ErrUnauthorized
	}
	raw, err := base64.RawURLEncoding.DecodeString(body)
	if err != nil {
		return Claims{}, ErrUnauthorized
	}
	var c Claims
	if err := json.Unmarshal(raw, &c); err != nil {
		return Claims{}, ErrUnauthorized
	}
	if c.UserID == "" || c.DeviceID == "" || time.Now().Unix() >= c.Exp {
		return Claims{}, ErrUnauthorized
	}
	return c, nil
}

func sign(secret []byte, body string) string {
	mac := hmac.New(sha256.New, secret)
	mac.Write([]byte(body))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// TokenHash is what the server stores; raw tokens never touch the database.
func TokenHash(token string) []byte {
	sum := sha256.Sum256([]byte(token))
	return sum[:]
}
