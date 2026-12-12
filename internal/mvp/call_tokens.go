package mvp

// LiveKit access tokens.
//
// Media never transits the backend. A client joins the LiveKit SFU directly,
// presenting a short-lived JWT that says which room it may join and what it
// may do there. This file is the only place that knows the LiveKit API secret:
// the secret is read from the environment, used as an HMAC key and never
// returned in a response, a log line or an error message.
//
// Configuration (required for calling; without it the API answers
// 503 livekit_unavailable instead of handing out a token that cannot work):
//
//	NEXUS_LIVEKIT_API_KEY     the LiveKit key id, also the JWT issuer
//	NEXUS_LIVEKIT_API_SECRET  the HMAC secret; never leaves the server
//	NEXUS_LIVEKIT_URL         what the CLIENT dials, e.g. wss://nexus.example/livekit
//
// Token shape (LiveKit's documented access-token format):
//
//	header  {"alg":"HS256","typ":"JWT"}
//	claims  iss = API key, sub = device id (one participant per device),
//	        iat/nbf/exp, video = {roomJoin, room = call id, canPublish, canSubscribe}
//
// The lifetime is 10 minutes. A rejoin asks GET /v1/calls/{id} for a fresh
// token; the API secret is not needed by the client for that.

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"time"
)

const (
	liveKitENVKey    = "NEXUS_LIVEKIT_API_KEY"
	liveKitENVSecret = "NEXUS_LIVEKIT_API_SECRET"
	liveKitENVURL    = "NEXUS_LIVEKIT_URL"

	// liveKitTokenTTL is the hard maximum the task allows (exp <= 10 min).
	// Tokens are only useful for joining a room, not for a whole call: LiveKit
	// keeps the connection after the token expires, but a new join/rejoin must
	// mint another one.
	liveKitTokenTTL = 10 * time.Minute

	// A token must never be valid "in the future", but phone clocks drift by a
	// few seconds and a token rejected as not-yet-valid is an unexplainable
	// call failure. Five seconds of skew absorbs it without extending the
	// 10-minute lifetime.
	liveKitNotBeforeSkew = 5 * time.Second
)

// errLiveKitUnavailable means calling is not configured on this process. It is
// a 503 for the client and never a fake token.
var errLiveKitUnavailable = errors.New("livekit_unavailable")

type liveKitConfig struct {
	key    string
	secret string
	// url is the endpoint clients dial (wss://...). It is public: the LiveKit
	// API secret is not.
	url string
}

// liveKitFromEnv reads the LiveKit configuration. Every call path that would
// mint a token goes through it, so a process without configuration can never
// create a call that no client could join.
func liveKitFromEnv() (liveKitConfig, bool) {
	cfg := liveKitConfig{
		key:    strings.TrimSpace(os.Getenv(liveKitENVKey)),
		secret: strings.TrimSpace(os.Getenv(liveKitENVSecret)),
		url:    strings.TrimRight(strings.TrimSpace(os.Getenv(liveKitENVURL)), "/"),
	}
	if cfg.key == "" || cfg.secret == "" || cfg.url == "" {
		return liveKitConfig{}, false
	}
	return cfg, true
}

// liveKitVideoGrant is the subset of LiveKit's video grant the product needs.
// canPublish/canSubscribe are both true: a call is bidirectional.
type liveKitVideoGrant struct {
	RoomJoin     bool   `json:"roomJoin"`
	Room         string `json:"room"`
	CanPublish   bool   `json:"canPublish"`
	CanSubscribe bool   `json:"canSubscribe"`
}

type liveKitClaims struct {
	Iss   string            `json:"iss"`
	Sub   string            `json:"sub"`
	Iat   int64             `json:"iat"`
	Nbf   int64             `json:"nbf"`
	Exp   int64             `json:"exp"`
	Video liveKitVideoGrant `json:"video"`
}

// liveKitSession is what the client needs to join the room. It is embedded in
// API responses; the secret is not part of it and must never be added.
type liveKitSession struct {
	URL       string `json:"url"`
	Token     string `json:"token"`
	Room      string `json:"room"`
	Identity  string `json:"identity"`
	ExpiresAt string `json:"expires_at"`
}

func b64url(raw []byte) string { return base64.RawURLEncoding.EncodeToString(raw) }

// mintToken returns a signed token plus its expiry. room is the call id and
// identity is the device id, so two devices of the same account appear as two
// participants and the server can tell them apart.
func (cfg liveKitConfig) mintToken(room, identity string, now time.Time) (string, time.Time, error) {
	if cfg.key == "" || cfg.secret == "" {
		return "", time.Time{}, errLiveKitUnavailable
	}
	expiresAt := now.Add(liveKitTokenTTL).UTC()
	header, err := json.Marshal(map[string]string{"alg": "HS256", "typ": "JWT"})
	if err != nil {
		return "", time.Time{}, err
	}
	claims, err := json.Marshal(liveKitClaims{
		Iss: cfg.key,
		Sub: identity,
		Iat: now.Unix(),
		Nbf: now.Add(-liveKitNotBeforeSkew).Unix(),
		Exp: expiresAt.Unix(),
		Video: liveKitVideoGrant{
			RoomJoin:     true,
			Room:         room,
			CanPublish:   true,
			CanSubscribe: true,
		},
	})
	if err != nil {
		return "", time.Time{}, err
	}
	signingInput := b64url(header) + "." + b64url(claims)
	mac := hmac.New(sha256.New, []byte(cfg.secret))
	mac.Write([]byte(signingInput))
	return signingInput + "." + b64url(mac.Sum(nil)), expiresAt, nil
}

// newCallLiveKit mints the token a client needs to join one call. It is called
// for the device that makes the request: creating a call delivers the caller's
// token, accepting delivers the callee's.
func newCallLiveKit(cfg liveKitConfig, callID, deviceID string, now time.Time) (liveKitSession, error) {
	token, expiresAt, err := cfg.mintToken(callID, deviceID, now)
	if err != nil {
		return liveKitSession{}, err
	}
	return liveKitSession{
		URL:       cfg.url,
		Token:     token,
		Room:      callID,
		Identity:  deviceID,
		ExpiresAt: expiresAt.UTC().Format(time.RFC3339),
	}, nil
}
