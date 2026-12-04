// Package attestation verifies that a registration comes from a genuine app
// on a genuine device, when the platform offers such a statement.
//
// It is a signal, not a gate. Apple App Attest is unavailable in the
// simulator, on old hardware and in some regions; Play Integrity is absent on
// devices without Google services. Refusing those people would exclude real
// users to stop a bot that can buy a phone. So an unavailable verifier returns
// "not verified", the registration continues with tighter limits, and a
// present-but-invalid statement is rejected because that is evidence of
// tampering rather than absence.
package attestation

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
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

type Request struct {
	Platform  string
	Token     string
	KeyID     string
	Challenge string
}

type Result struct {
	Verified bool
	Platform string
	Reason   string
}

type Verifier interface {
	Available(platform string) bool
	Verify(ctx context.Context, req Request) (Result, error)
}

// None is the default: no platform verifier configured.
type None struct{}

func (None) Available(string) bool { return false }
func (None) Verify(context.Context, Request) (Result, error) {
	return Result{Reason: "not_configured"}, nil
}

// Set dispatches to the verifier for a platform. A missing entry is treated as
// unavailable, never as success.
type Set struct {
	Apple Verifier
	Play  Verifier
}

func (s Set) Available(platform string) bool {
	switch platform {
	case "ios":
		return s.Apple != nil && s.Apple.Available(platform)
	case "android":
		return s.Play != nil && s.Play.Available(platform)
	}
	return false
}

func (s Set) Verify(ctx context.Context, req Request) (Result, error) {
	switch req.Platform {
	case "ios":
		if s.Apple == nil || !s.Apple.Available(req.Platform) {
			return Result{Platform: req.Platform, Reason: "not_configured"}, nil
		}
		return s.Apple.Verify(ctx, req)
	case "android":
		if s.Play == nil || !s.Play.Available(req.Platform) {
			return Result{Platform: req.Platform, Reason: "not_configured"}, nil
		}
		return s.Play.Verify(ctx, req)
	default:
		return Result{Platform: req.Platform, Reason: "unsupported_platform"}, nil
	}
}

// --- Play Integrity --------------------------------------------------------

type PlayConfig struct {
	PackageName    string
	Endpoint       string
	AllowedDigests []string
	TokenSource    TokenSource
	HTTPClient     *http.Client
}

type TokenSource interface {
	Token(ctx context.Context) (string, error)
}

type staticToken string

func (t staticToken) Token(context.Context) (string, error) { return string(t), nil }

// Play verifies an Android integrity token through Google's decode endpoint.
type Play struct {
	cfg PlayConfig
}

func NewPlay(cfg PlayConfig) *Play {
	if cfg.Endpoint == "" {
		cfg.Endpoint = "https://playintegrity.googleapis.com/v1"
	}
	if cfg.HTTPClient == nil {
		cfg.HTTPClient = &http.Client{Timeout: 10 * time.Second}
	}
	cfg.Endpoint = strings.TrimSuffix(cfg.Endpoint, "/")
	return &Play{cfg: cfg}
}

func (p *Play) Available(string) bool {
	return p != nil && p.cfg.PackageName != "" && p.cfg.TokenSource != nil
}

func (p *Play) Verify(ctx context.Context, req Request) (Result, error) {
	res := Result{Platform: "android"}
	if !p.Available("android") {
		res.Reason = "not_configured"
		return res, nil
	}
	if req.Token == "" {
		return res, fmt.Errorf("attestation: empty Play Integrity token")
	}
	token, err := p.cfg.TokenSource.Token(ctx)
	if err != nil {
		return res, fmt.Errorf("attestation: google credentials: %w", err)
	}
	body, _ := json.Marshal(map[string]string{"integrity_token": req.Token})
	url := p.cfg.Endpoint + "/" + url.PathEscape(p.cfg.PackageName) + ":decodeIntegrityToken"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, url, strings.NewReader(string(body)))
	if err != nil {
		return res, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Authorization", "Bearer "+token)
	resp, err := p.cfg.HTTPClient.Do(httpReq)
	if err != nil {
		return res, fmt.Errorf("attestation: play integrity: %w", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return res, fmt.Errorf("attestation: play integrity returned %d", resp.StatusCode)
	}
	var out struct {
		Payload struct {
			RequestDetails struct {
				PackageName string `json:"requestPackageName"`
			} `json:"requestDetails"`
			AppIntegrity struct {
				Verdict     string   `json:"appRecognitionVerdict"`
				PackageName string   `json:"packageName"`
				CertDigests []string `json:"certificateSha256Digest"`
			} `json:"appIntegrity"`
			DeviceIntegrity struct {
				Verdicts []string `json:"deviceRecognitionVerdict"`
			} `json:"deviceIntegrity"`
		} `json:"tokenPayloadExternal"`
	}
	if err := json.Unmarshal(raw, &out); err != nil {
		return res, fmt.Errorf("attestation: invalid Play Integrity response")
	}
	if out.Payload.AppIntegrity.Verdict != "PLAY_RECOGNIZED" {
		res.Reason = "app_not_recognized"
		return res, nil
	}
	if out.Payload.AppIntegrity.PackageName != "" && out.Payload.AppIntegrity.PackageName != p.cfg.PackageName {
		res.Reason = "package_mismatch"
		return res, nil
	}
	deviceOK := false
	for _, v := range out.Payload.DeviceIntegrity.Verdicts {
		if v == "MEETS_DEVICE_INTEGRITY" {
			deviceOK = true
		}
	}
	if !deviceOK {
		res.Reason = "device_integrity"
		return res, nil
	}
	if len(p.cfg.AllowedDigests) > 0 {
		match := false
		for _, got := range out.Payload.AppIntegrity.CertDigests {
			for _, want := range p.cfg.AllowedDigests {
				if strings.EqualFold(got, want) {
					match = true
				}
			}
		}
		if !match {
			res.Reason = "certificate_mismatch"
			return res, nil
		}
	}
	res.Verified = true
	res.Reason = "verified"
	return res, nil
}

// --- Google service account ------------------------------------------------

// ServiceAccount mints OAuth2 access tokens for the Play Integrity API. It
// reads the JSON key Google issues, signs a JWT assertion with RS256 and
// exchanges it at the token endpoint. The key never leaves the process.
type ServiceAccount struct {
	email    string
	key      *rsa.PrivateKey
	tokenURI string
	scope    string
	client   *http.Client

	mu      sync.Mutex
	token   string
	expires time.Time
}

type serviceAccountFile struct {
	ClientEmail string `json:"client_email"`
	PrivateKey  string `json:"private_key"`
	TokenURI    string `json:"token_uri"`
}

func LoadServiceAccount(path, scope string) (*ServiceAccount, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseServiceAccount(raw, scope)
}

func ParseServiceAccount(raw []byte, scope string) (*ServiceAccount, error) {
	var f serviceAccountFile
	if err := json.Unmarshal(raw, &f); err != nil {
		return nil, fmt.Errorf("attestation: service account JSON: %w", err)
	}
	block, _ := pem.Decode([]byte(f.PrivateKey))
	if block == nil {
		return nil, fmt.Errorf("attestation: service account key is not PEM")
	}
	var key *rsa.PrivateKey
	if k, err := x509.ParsePKCS8PrivateKey(block.Bytes); err == nil {
		var ok bool
		key, ok = k.(*rsa.PrivateKey)
		if !ok {
			return nil, fmt.Errorf("attestation: service account key is not RSA")
		}
	} else if k, err := x509.ParsePKCS1PrivateKey(block.Bytes); err == nil {
		key = k
	} else {
		return nil, fmt.Errorf("attestation: cannot parse service account key")
	}
	if f.ClientEmail == "" || f.TokenURI == "" {
		return nil, fmt.Errorf("attestation: service account JSON is incomplete")
	}
	return &ServiceAccount{
		email: f.ClientEmail, key: key, tokenURI: f.TokenURI, scope: scope,
		client: &http.Client{Timeout: 10 * time.Second},
	}, nil
}

func (s *ServiceAccount) Token(ctx context.Context) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.token != "" && time.Now().Before(s.expires.Add(-time.Minute)) {
		return s.token, nil
	}
	now := time.Now()
	header := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	claims, _ := json.Marshal(map[string]any{
		"iss": s.email, "scope": s.scope, "aud": s.tokenURI,
		"iat": now.Unix(), "exp": now.Add(time.Hour).Unix(),
	})
	payload := base64.RawURLEncoding.EncodeToString(claims)
	signing := header + "." + payload
	sum := sha256.Sum256([]byte(signing))
	sig, err := rsa.SignPKCS1v15(rand.Reader, s.key, crypto.SHA256, sum[:])
	if err != nil {
		return "", err
	}
	assertion := signing + "." + base64.RawURLEncoding.EncodeToString(sig)
	form := url.Values{
		"grant_type": {"urn:ietf:params:oauth:grant-type:jwt-bearer"},
		"assertion":  {assertion},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.tokenURI, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := s.client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("attestation: token endpoint returned %d", resp.StatusCode)
	}
	var out struct {
		AccessToken string `json:"access_token"`
		ExpiresIn   int    `json:"expires_in"`
	}
	if err := json.Unmarshal(body, &out); err != nil || out.AccessToken == "" {
		return "", fmt.Errorf("attestation: token endpoint returned no token")
	}
	s.token = out.AccessToken
	s.expires = now.Add(time.Duration(out.ExpiresIn) * time.Second)
	return s.token, nil
}

// FromEnv builds the platform set. Play Integrity is enabled only when the
// package name and credentials are present; App Attest only when Apple's roots
// are configured. Anything missing stays unavailable rather than permissive.
func FromEnv() (Verifier, error) {
	set := Set{}
	if pkg := strings.TrimSpace(os.Getenv("NEXUS_PLAY_INTEGRITY_PACKAGE")); pkg != "" {
		var source TokenSource
		if path := strings.TrimSpace(os.Getenv("NEXUS_PLAY_INTEGRITY_SA")); path != "" {
			sa, err := LoadServiceAccount(path, "https://www.googleapis.com/auth/playintegrity")
			if err != nil {
				return nil, err
			}
			source = sa
		} else if tok := strings.TrimSpace(os.Getenv("NEXUS_PLAY_INTEGRITY_TOKEN")); tok != "" {
			// A static token is for a gateway that terminates Google auth, and
			// for tests. It is documented as such, not as production.
			source = staticToken(tok)
		}
		if source != nil {
			set.Play = NewPlay(PlayConfig{
				PackageName: pkg,
				Endpoint:    strings.TrimSpace(os.Getenv("NEXUS_PLAY_INTEGRITY_ENDPOINT")),
				TokenSource: source,
			})
		}
	}
	if roots := strings.TrimSpace(os.Getenv("NEXUS_APPATTEST_ROOTS")); roots != "" {
		apple, err := NewApple(AppleConfig{
			BundleID: strings.TrimSpace(os.Getenv("NEXUS_APPATTEST_BUNDLE_ID")),
			TeamID:   strings.TrimSpace(os.Getenv("NEXUS_APPATTEST_TEAM_ID")),
			RootsPEM: roots,
		})
		if err != nil {
			return nil, err
		}
		set.Apple = apple
	}
	if set.Apple == nil && set.Play == nil {
		return None{}, nil
	}
	return set, nil
}
