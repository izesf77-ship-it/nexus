package delivery

import (
	"context"
	"time"
)

// Seed helpers exist for POC tests and the load harness. They write the same
// tables the real auth/users modules will own in Stage 2.

func (s *Store) CreateUser(ctx context.Context, displayName string) (string, error) {
	id := NewULID()
	_, err := s.pool.Exec(ctx, `
		INSERT INTO users (id, display_name, status) VALUES ($1, $2, 'active')`, id, displayName)
	return id, err
}

// CreateDevice stores a token hash (never the token) and returns the device id.
func (s *Store) CreateDevice(ctx context.Context, deviceID, userID, platform, name string, tokenHash []byte) error {
	_, err := s.pool.Exec(ctx, `
		INSERT INTO devices (id, user_id, platform, name, auth_token_hash, last_seen_at)
		VALUES ($1, $2, $3, $4, $5, now())`, deviceID, userID, platform, name, tokenHash)
	return err
}

// CreateDirectChat creates a two-member direct chat.
func (s *Store) CreateDirectChat(ctx context.Context, userA, userB string) (string, error) {
	id := NewULID()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		INSERT INTO chats (id, type, created_by, encryption) VALUES ($1, 'direct', $2, 'none')`,
		id, userA); err != nil {
		return "", err
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO chat_members (chat_id, user_id, role) VALUES ($1, $2, 'member'), ($1, $3, 'member')`,
		id, userA, userB); err != nil {
		return "", err
	}
	return id, tx.Commit(ctx)
}

// SeedEnv is the token bundle returned to tests and the dev seed endpoint.
type SeedEnv struct {
	UserID   string `json:"user_id"`
	DeviceID string `json:"device_id"`
	Token    string `json:"token"`
}

// NewDevice issues a token bound to a fresh device id and persists the hash.
func NewDevice(ctx context.Context, store *Store, secret []byte, userID, platform, name string) (SeedEnv, error) {
	deviceID := NewULID()
	token := IssueToken(secret, userID, deviceID, 24*time.Hour)
	if err := store.CreateDevice(ctx, deviceID, userID, platform, name, TokenHash(token)); err != nil {
		return SeedEnv{}, err
	}
	return SeedEnv{UserID: userID, DeviceID: deviceID, Token: token}, nil
}

// SeedChat creates two users, one device each, a direct chat and tokens.
func SeedChat(ctx context.Context, store *Store, secret []byte) (a, b SeedEnv, chatID string, err error) {
	ua, err := store.CreateUser(ctx, "Alice")
	if err != nil {
		return a, b, "", err
	}
	ub, err := store.CreateUser(ctx, "Bob")
	if err != nil {
		return a, b, "", err
	}
	if a, err = NewDevice(ctx, store, secret, ua, "ios", "Alice iPhone"); err != nil {
		return a, b, "", err
	}
	if b, err = NewDevice(ctx, store, secret, ub, "android", "Bob Pixel"); err != nil {
		return a, b, "", err
	}
	chatID, err = store.CreateDirectChat(ctx, ua, ub)
	if err != nil {
		return a, b, "", err
	}
	return a, b, chatID, nil
}
