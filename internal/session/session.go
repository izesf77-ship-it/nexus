// Package session implements opaque access/refresh sessions with rotation,
// reuse detection and one-time WebSocket tickets (ADR-0012).
package session

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

var (
	ErrUnauthorized = errors.New("unauthorized")
	ErrExpired      = errors.New("expired")
	ErrReuse        = errors.New("refresh token reuse detected")
	ErrNotFound     = errors.New("not found")
)

type Config struct {
	AccessTTL  time.Duration
	RefreshTTL time.Duration
	TicketTTL  time.Duration
}

func DefaultConfig() Config {
	return Config{AccessTTL: 15 * time.Minute, RefreshTTL: 60 * 24 * time.Hour, TicketTTL: 60 * time.Second}
}

type Tokens struct {
	SessionID      string    `json:"session_id"`
	AccessToken    string    `json:"access_token"`
	RefreshToken   string    `json:"refresh_token"`
	AccessExpires  time.Time `json:"access_expires_at"`
	RefreshExpires time.Time `json:"refresh_expires_at"`
}

type Claims struct {
	UserID    string
	DeviceID  string
	SessionID string
}

type SessionInfo struct {
	ID         string     `json:"id"`
	DeviceID   string     `json:"device_id"`
	CreatedAt  time.Time  `json:"created_at"`
	LastUsedAt *time.Time `json:"last_used_at"`
	RevokedAt  *time.Time `json:"revoked_at"`
}

type Service struct {
	pool *pgxpool.Pool
	cfg  Config
	now  func() time.Time
}

func New(pool *pgxpool.Pool, cfg Config) *Service {
	return &Service{pool: pool, cfg: cfg, now: time.Now}
}

func (s *Service) Pool() *pgxpool.Pool { return s.pool }

// Create opens a new session bound to a device.
func (s *Service) Create(ctx context.Context, userID, deviceID string) (Tokens, error) {
	access := randomToken(32)
	refresh := randomToken(32)
	sessionID := randomToken(16)

	accessExp := s.now().Add(s.cfg.AccessTTL)
	refreshExp := s.now().Add(s.cfg.RefreshTTL)

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Tokens{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		INSERT INTO sessions (id, user_id, device_id, access_hash, access_expires, created_at)
		VALUES ($1, $2, $3, $4, $5, now())`,
		sessionID, userID, deviceID, hash(access), accessExp); err != nil {
		return Tokens{}, err
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO refresh_tokens (id, session_id, token_hash, expires_at)
		VALUES ($1, $2, $3, $4)`,
		randomToken(16), sessionID, hash(refresh), refreshExp); err != nil {
		return Tokens{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Tokens{}, err
	}
	return Tokens{SessionID: sessionID, AccessToken: access, RefreshToken: refresh,
		AccessExpires: accessExp, RefreshExpires: refreshExp}, nil
}

func (s *Service) Introspect(ctx context.Context, access string) (Claims, error) {
	if access == "" {
		return Claims{}, ErrUnauthorized
	}
	var c Claims
	err := s.pool.QueryRow(ctx, `
		SELECT user_id, device_id, id FROM sessions
		WHERE access_hash = $1 AND revoked_at IS NULL AND access_expires > now()`,
		hash(access)).Scan(&c.UserID, &c.DeviceID, &c.SessionID)
	if errors.Is(err, pgx.ErrNoRows) {
		return Claims{}, ErrUnauthorized
	}
	if err != nil {
		return Claims{}, err
	}
	_, _ = s.pool.Exec(ctx, `UPDATE sessions SET last_used_at = now() WHERE id = $1`, c.SessionID)
	return c, nil
}

// Refresh rotates the refresh token and the access token.
func (s *Service) Refresh(ctx context.Context, refresh string) (Tokens, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Tokens{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var sessionID, userID, deviceID string
	var usedAt *time.Time
	var expiresAt time.Time
	err = tx.QueryRow(ctx, `
		SELECT r.session_id, s.user_id, s.device_id, r.used_at, r.expires_at
		FROM refresh_tokens r JOIN sessions s ON s.id = r.session_id
		WHERE r.token_hash = $1 AND s.revoked_at IS NULL
		FOR UPDATE OF r`, hash(refresh)).Scan(&sessionID, &userID, &deviceID, &usedAt, &expiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return Tokens{}, ErrUnauthorized
	}
	if err != nil {
		return Tokens{}, err
	}
	if usedAt != nil {
		// Reuse of a rotated token: assume theft, revoke the whole session.
		_, _ = tx.Exec(ctx, `UPDATE sessions SET revoked_at = now(), revoked_reason = 'refresh_reuse' WHERE id = $1`, sessionID)
		_, _ = tx.Exec(ctx, `
			INSERT INTO security_events (user_id, device_id, kind, severity, metadata)
			VALUES ($1, $2, 'refresh_reuse', 'critical', '{}'::jsonb)`, userID, deviceID)
		if err := tx.Commit(ctx); err != nil {
			return Tokens{}, err
		}
		return Tokens{}, ErrReuse
	}
	if s.now().After(expiresAt) {
		return Tokens{}, ErrExpired
	}

	newAccess := randomToken(32)
	newRefresh := randomToken(32)
	accessExp := s.now().Add(s.cfg.AccessTTL)
	refreshExp := s.now().Add(s.cfg.RefreshTTL)

	if _, err := tx.Exec(ctx, `
		UPDATE refresh_tokens SET used_at = now(), replaced_by = $1 WHERE token_hash = $2`,
		randomToken(16), hash(refresh)); err != nil {
		return Tokens{}, err
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO refresh_tokens (id, session_id, token_hash, expires_at) VALUES ($1, $2, $3, $4)`,
		randomToken(16), sessionID, hash(newRefresh), refreshExp); err != nil {
		return Tokens{}, err
	}
	if _, err := tx.Exec(ctx, `
		UPDATE sessions SET access_hash = $1, access_expires = $2, last_used_at = now() WHERE id = $3`,
		hash(newAccess), accessExp, sessionID); err != nil {
		return Tokens{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Tokens{}, err
	}
	return Tokens{SessionID: sessionID, AccessToken: newAccess, RefreshToken: newRefresh,
		AccessExpires: accessExp, RefreshExpires: refreshExp}, nil
}

func (s *Service) Revoke(ctx context.Context, sessionID string) error {
	tag, err := s.pool.Exec(ctx, `
		UPDATE sessions SET revoked_at = now(), revoked_reason = 'user_revoked'
		WHERE id = $1 AND revoked_at IS NULL`, sessionID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return ErrNotFound
	}
	return nil
}

func (s *Service) RevokeAll(ctx context.Context, userID string) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE sessions SET revoked_at = now(), revoked_reason = 'user_revoked_all'
		WHERE user_id = $1 AND revoked_at IS NULL`, userID)
	return err
}

func (s *Service) List(ctx context.Context, userID string) ([]SessionInfo, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT id, device_id, created_at, last_used_at, revoked_at
		FROM sessions WHERE user_id = $1 ORDER BY created_at DESC`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []SessionInfo
	for rows.Next() {
		var si SessionInfo
		if err := rows.Scan(&si.ID, &si.DeviceID, &si.CreatedAt, &si.LastUsedAt, &si.RevokedAt); err != nil {
			return nil, err
		}
		out = append(out, si)
	}
	return out, rows.Err()
}

// IssueWSTicket returns a one-time short-lived ticket for a WebSocket upgrade.
func (s *Service) IssueWSTicket(ctx context.Context, sessionID string) (string, error) {
	var userID, deviceID string
	err := s.pool.QueryRow(ctx, `
		SELECT user_id, device_id FROM sessions
		WHERE id = $1 AND revoked_at IS NULL`, sessionID).Scan(&userID, &deviceID)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", ErrUnauthorized
	}
	if err != nil {
		return "", err
	}
	ticket := randomToken(16)
	_, err = s.pool.Exec(ctx, `
		INSERT INTO ws_tickets (ticket_hash, session_id, user_id, device_id, expires_at)
		VALUES ($1, $2, $3, $4, $5)`,
		hash(ticket), sessionID, userID, deviceID, s.now().Add(s.cfg.TicketTTL))
	if err != nil {
		return "", err
	}
	return ticket, nil
}

// ConsumeWSTicket atomically validates and burns a ticket.
func (s *Service) ConsumeWSTicket(ctx context.Context, ticket string) (Claims, error) {
	var c Claims
	err := s.pool.QueryRow(ctx, `
		UPDATE ws_tickets SET used_at = now()
		WHERE ticket_hash = $1 AND used_at IS NULL AND expires_at > now()
		RETURNING session_id, user_id, device_id`, hash(ticket)).Scan(&c.SessionID, &c.UserID, &c.DeviceID)
	if errors.Is(err, pgx.ErrNoRows) {
		return Claims{}, ErrUnauthorized
	}
	return c, err
}

// Event records an audit event.
func (s *Service) Event(ctx context.Context, userID, deviceID, kind, severity string) {
	_, _ = s.pool.Exec(ctx, `
		INSERT INTO security_events (user_id, device_id, kind, severity)
		VALUES (nullif($1, ''), nullif($2, ''), $3, $4)`, userID, deviceID, kind, severity)
}

func randomToken(n int) string {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		panic(fmt.Sprintf("crypto/rand: %v", err))
	}
	return base64.RawURLEncoding.EncodeToString(buf)
}

func hash(token string) []byte {
	sum := sha256.Sum256([]byte(token))
	return sum[:]
}
