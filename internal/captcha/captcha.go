// Package captcha verifies a risk-triggered challenge. It is deliberately
// optional: when no secret is configured the verifier is disabled and the
// registration path never asks for a token. Turning it on is an environment
// change, not a code change.
package captcha

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

type Verifier interface {
	Enabled() bool
	Verify(ctx context.Context, token, ip string) error
}

// Disabled is used when no provider is configured.
type Disabled struct{}

func (Disabled) Enabled() bool { return false }
func (Disabled) Verify(context.Context, string, string) error {
	return fmt.Errorf("captcha is not configured")
}

// Turnstile speaks the Cloudflare Turnstile / hCaptcha siteverify shape.
type Turnstile struct {
	secret   string
	endpoint string
	client   *http.Client
}

func FromEnv() Verifier {
	secret := strings.TrimSpace(os.Getenv("NEXUS_CAPTCHA_SECRET"))
	if secret == "" {
		return Disabled{}
	}
	endpoint := strings.TrimSpace(os.Getenv("NEXUS_CAPTCHA_ENDPOINT"))
	if endpoint == "" {
		endpoint = "https://challenges.cloudflare.com/turnstile/v0/siteverify"
	}
	return &Turnstile{
		secret:   secret,
		endpoint: endpoint,
		client:   &http.Client{Timeout: 5 * time.Second},
	}
}

func NewTurnstile(secret, endpoint string, client *http.Client) *Turnstile {
	if client == nil {
		client = &http.Client{Timeout: 5 * time.Second}
	}
	return &Turnstile{secret: secret, endpoint: endpoint, client: client}
}

func (t *Turnstile) Enabled() bool { return t != nil && t.secret != "" }

func (t *Turnstile) Verify(ctx context.Context, token, ip string) error {
	if !t.Enabled() {
		return fmt.Errorf("captcha is not configured")
	}
	if strings.TrimSpace(token) == "" {
		return fmt.Errorf("captcha token is required")
	}
	form := url.Values{"secret": {t.secret}, "response": {token}}
	if ip != "" {
		form.Set("remoteip", ip)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, t.endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := t.client.Do(req)
	if err != nil {
		return fmt.Errorf("captcha: %w", err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	var out struct {
		Success    bool     `json:"success"`
		ErrorCodes []string `json:"error-codes"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		return fmt.Errorf("captcha: invalid response")
	}
	if !out.Success {
		return fmt.Errorf("captcha: rejected (%s)", strings.Join(out.ErrorCodes, ","))
	}
	return nil
}
