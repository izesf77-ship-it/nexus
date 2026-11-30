package session

import (
	"context"
	"crypto/rand"
	"encoding/base32"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

func testPool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	dsn := os.Getenv("NEXUS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("NEXUS_TEST_DATABASE_URL is not set")
	}
	pool, err := pgxpool.New(context.Background(), dsn)
	if err != nil {
		t.Fatalf("pool: %v", err)
	}
	if err := pool.Ping(context.Background()); err != nil {
		t.Fatalf("ping: %v", err)
	}
	_, err = pool.Exec(context.Background(),
		`TRUNCATE sessions, refresh_tokens, security_events, ws_tickets, devices, users CASCADE`)
	if err != nil {
		t.Fatalf("truncate: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

var idEncoding = base32.NewEncoding("0123456789ABCDEFGHJKMNPQRSTVWXYZ").WithPadding(base32.NoPadding)

func newID(t *testing.T) string {
	t.Helper()
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err != nil {
		t.Fatal(err)
	}
	return idEncoding.EncodeToString(buf)[:26]
}

func seedUserDevice(t *testing.T, pool *pgxpool.Pool) (string, string) {
	t.Helper()
	ctx := context.Background()
	userID, deviceID := newID(t), newID(t)
	if _, err := pool.Exec(ctx, `INSERT INTO users (id, display_name) VALUES ($1, 'Test')`, userID); err != nil {
		t.Fatalf("user: %v", err)
	}
	if _, err := pool.Exec(ctx, `
		INSERT INTO devices (id, user_id, platform, name) VALUES ($1, $2, 'ios', 'iPhone')`,
		deviceID, userID); err != nil {
		t.Fatalf("device: %v", err)
	}
	return userID, deviceID
}

func newService(pool *pgxpool.Pool) *Service {
	cfg := DefaultConfig()
	return New(pool, cfg)
}

func TestCreateIntrospectRevoke(t *testing.T) {
	pool := testPool(t)
	userID, deviceID := seedUserDevice(t, pool)
	svc := newService(pool)
	ctx := context.Background()

	tokens, err := svc.Create(ctx, userID, deviceID)
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	claims, err := svc.Introspect(ctx, tokens.AccessToken)
	if err != nil {
		t.Fatalf("introspect: %v", err)
	}
	if claims.UserID != userID || claims.DeviceID != deviceID || claims.SessionID != tokens.SessionID {
		t.Fatalf("claims = %+v", claims)
	}

	if err := svc.Revoke(ctx, tokens.SessionID); err != nil {
		t.Fatalf("revoke: %v", err)
	}
	if _, err := svc.Introspect(ctx, tokens.AccessToken); err == nil {
		t.Fatal("revoked session still valid")
	}
}

func TestRefreshRotatesAndReuseRevokes(t *testing.T) {
	pool := testPool(t)
	userID, deviceID := seedUserDevice(t, pool)
	svc := newService(pool)
	ctx := context.Background()

	first, err := svc.Create(ctx, userID, deviceID)
	if err != nil {
		t.Fatal(err)
	}
	second, err := svc.Refresh(ctx, first.RefreshToken)
	if err != nil {
		t.Fatalf("refresh: %v", err)
	}
	if second.RefreshToken == first.RefreshToken {
		t.Fatal("refresh token was not rotated")
	}
	if _, err := svc.Introspect(ctx, second.AccessToken); err != nil {
		t.Fatalf("new access: %v", err)
	}
	if _, err := svc.Introspect(ctx, first.AccessToken); err == nil {
		t.Fatal("old access token still valid after rotation")
	}

	// Reuse of the rotated token must revoke the family.
	if _, err := svc.Refresh(ctx, first.RefreshToken); err != ErrReuse {
		t.Fatalf("reuse err = %v, want ErrReuse", err)
	}
	if _, err := svc.Refresh(ctx, second.RefreshToken); err == nil {
		t.Fatal("session family was not revoked after reuse")
	}
	var n int
	if err := pool.QueryRow(ctx, `
		SELECT count(*) FROM security_events WHERE kind='refresh_reuse' AND severity='critical'`).Scan(&n); err != nil {
		t.Fatalf("events: %v", err)
	}
	if n != 1 {
		t.Fatalf("security events = %d, want 1", n)
	}
}

func TestExpiredAccessAndRefreshRejected(t *testing.T) {
	pool := testPool(t)
	userID, deviceID := seedUserDevice(t, pool)
	svc := newService(pool)
	ctx := context.Background()

	tokens, err := svc.Create(ctx, userID, deviceID)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `UPDATE sessions SET access_expires = now() - interval '1 minute' WHERE id=$1`, tokens.SessionID); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.Introspect(ctx, tokens.AccessToken); err == nil {
		t.Fatal("expired access accepted")
	}
	if _, err := pool.Exec(ctx, `UPDATE refresh_tokens SET expires_at = now() - interval '1 minute' WHERE session_id=$1`, tokens.SessionID); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.Refresh(ctx, tokens.RefreshToken); err != ErrExpired {
		t.Fatalf("refresh err = %v, want ErrExpired", err)
	}
}

func TestRevokeAllAndList(t *testing.T) {
	pool := testPool(t)
	userID, deviceID := seedUserDevice(t, pool)
	svc := newService(pool)
	ctx := context.Background()

	t1, _ := svc.Create(ctx, userID, deviceID)
	t2, _ := svc.Create(ctx, userID, deviceID)
	sessions, err := svc.List(ctx, userID)
	if err != nil || len(sessions) != 2 {
		t.Fatalf("list = %v, %v", sessions, err)
	}
	if err := svc.RevokeAll(ctx, userID); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.Introspect(ctx, t1.AccessToken); err == nil {
		t.Fatal("t1 valid after revoke all")
	}
	if _, err := svc.Introspect(ctx, t2.AccessToken); err == nil {
		t.Fatal("t2 valid after revoke all")
	}
}

func TestWSTicketIsOneTime(t *testing.T) {
	pool := testPool(t)
	userID, deviceID := seedUserDevice(t, pool)
	svc := newService(pool)
	ctx := context.Background()
	tokens, _ := svc.Create(ctx, userID, deviceID)

	ticket, err := svc.IssueWSTicket(ctx, tokens.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	claims, err := svc.ConsumeWSTicket(ctx, ticket)
	if err != nil {
		t.Fatalf("consume: %v", err)
	}
	if claims.DeviceID != deviceID {
		t.Fatalf("claims = %+v", claims)
	}
	if _, err := svc.ConsumeWSTicket(ctx, ticket); err == nil {
		t.Fatal("WS ticket reused")
	}

	if _, err := svc.IssueWSTicket(ctx, "missing"); err == nil {
		t.Fatal("ticket issued for unknown session")
	}
}

func TestUnknownTokensRejected(t *testing.T) {
	pool := testPool(t)
	svc := newService(pool)
	ctx := context.Background()
	if _, err := svc.Introspect(ctx, "nope"); err == nil {
		t.Fatal("unknown access accepted")
	}
	if _, err := svc.Refresh(ctx, "nope"); err == nil {
		t.Fatal("unknown refresh accepted")
	}
	_ = time.Now()
}
