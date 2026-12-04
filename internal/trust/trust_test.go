package trust

import (
	"context"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

func TestDefaultPolicyIsUsable(t *testing.T) {
	p := DefaultPolicy()
	for _, level := range []Level{LevelNew, LevelNormal, LevelRestricted, LevelBlocked} {
		if _, ok := p.Levels[level]; !ok {
			t.Fatalf("level %s has no limits", level)
		}
	}
	if p.Levels[LevelNormal].MessagesPerMinute <= p.Levels[LevelRestricted].MessagesPerMinute {
		t.Fatal("normal is not more permissive than restricted")
	}
	if p.Levels[LevelBlocked].MessagesPerMinute != 0 {
		t.Fatal("blocked can send")
	}
	if p.LimitsFor("unknown") != p.Levels[LevelRestricted] {
		t.Fatal("unknown level does not fall back to restricted")
	}
}

func TestLoadPolicyOverlay(t *testing.T) {
	dir := t.TempDir()
	path := dir + "/policy.json"
	raw := `{
		"normal_score": 70,
		"levels": {"normal": {"messages_per_minute": 5}}
	}`
	if err := os.WriteFile(path, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	p, err := LoadPolicy(path)
	if err != nil {
		t.Fatal(err)
	}
	if p.NormalScore != 70 {
		t.Fatalf("normal score = %d", p.NormalScore)
	}
	if p.Levels[LevelNormal].MessagesPerMinute != 5 {
		t.Fatalf("override missing: %+v", p.Levels[LevelNormal])
	}
	// Fields not mentioned keep their defaults.
	if p.Levels[LevelNormal].MessagesPerHour != DefaultPolicy().Levels[LevelNormal].MessagesPerHour {
		t.Fatal("unspecified field was zeroed")
	}
	if p.Levels[LevelNew].MessagesPerMinute != DefaultPolicy().Levels[LevelNew].MessagesPerMinute {
		t.Fatal("other level changed")
	}
	if _, err := LoadPolicy(dir + "/missing.json"); err == nil {
		t.Fatal("missing file accepted")
	}
}

func testPool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	dsn := os.Getenv("NEXUS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("NEXUS_TEST_DATABASE_URL is not set")
	}
	pool, err := pgxpool.New(context.Background(), dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	return pool
}

func insertUser(t *testing.T, pool *pgxpool.Pool, age time.Duration, verified bool) string {
	t.Helper()
	id := newID()
	var verifiedAt any
	if verified {
		verifiedAt = time.Now().Add(-time.Minute)
	}
	if _, err := pool.Exec(context.Background(), `
		INSERT INTO users (id, username, display_name, email, email_normalized, email_verified_at, created_at)
		VALUES ($1, $2, 'Test', $3, $3, $4, now() - $5::interval)`,
		id, "u"+id[10:], id[10:]+"@example.org", verifiedAt, age.String()); err != nil {
		t.Fatal(err)
	}
	return id
}

func TestNewAccountIsNewUntilEmailAndAge(t *testing.T) {
	pool := testPool(t)
	svc := New(pool, DefaultPolicy())
	ctx := context.Background()
	id := insertUser(t, pool, time.Hour, true)
	if err := svc.Initialize(ctx, pool, id, nil); err != nil {
		t.Fatal(err)
	}
	st, err := svc.For(ctx, id)
	if err != nil {
		t.Fatal(err)
	}
	if st.Level != LevelNew {
		t.Fatalf("fresh account = %s", st.Level)
	}

	// A day later, a verified account is normal. Age alone is not enough:
	// without the email signal the score stays below the threshold.
	svc.WithClock(func() time.Time { return time.Now().Add(25 * time.Hour) })
	st, err = svc.For(ctx, id)
	if err != nil {
		t.Fatal(err)
	}
	if st.Level != LevelNormal {
		t.Fatalf("verified account after a day = %s (score %d)", st.Level, st.Score)
	}

	unverified := insertUser(t, pool, 48*time.Hour, false)
	_ = svc.Initialize(ctx, pool, unverified, nil)
	st, err = svc.For(ctx, unverified)
	if err != nil {
		t.Fatal(err)
	}
	if st.Level != LevelNew {
		t.Fatalf("unverified account with age = %s", st.Level)
	}
}

func TestUpheldReportsRestrictAndAppealLifts(t *testing.T) {
	pool := testPool(t)
	svc := New(pool, DefaultPolicy())
	ctx := context.Background()
	id := insertUser(t, pool, 48*time.Hour, true)
	_ = svc.Initialize(ctx, pool, id, nil)

	for i := 0; i < 3; i++ {
		if _, err := pool.Exec(ctx, `
			INSERT INTO reports (id, reporter_id, target_user_id, category, status, reviewed_at)
			VALUES ($1, $2, $2, 'spam', 'upheld', now())`, newID(), id); err != nil {
			t.Fatal(err)
		}
	}
	st, err := svc.Recompute(ctx, id)
	if err != nil {
		t.Fatal(err)
	}
	if st.Level != LevelRestricted || st.ReasonCode != "reports_upheld" {
		t.Fatalf("state = %+v", st)
	}
	if !st.Appealable {
		t.Fatal("restriction is not appealable")
	}

	action, err := svc.ApplyAction(ctx, id, "restrict", "manual_restrict", "review", "admin", nil, "")
	if err != nil {
		t.Fatal(err)
	}
	st, _ = svc.For(ctx, id)
	if st.Level != LevelRestricted || !st.Manual {
		t.Fatalf("manual restrict not applied: %+v", st)
	}
	if err := svc.RevokeAction(ctx, action.ID, "accepted"); err != nil {
		t.Fatal(err)
	}
	st, _ = svc.For(ctx, id)
	if st.Manual {
		t.Fatalf("manual level survived revocation: %+v", st)
	}
}

func TestBlockRevokesSessions(t *testing.T) {
	pool := testPool(t)
	svc := New(pool, DefaultPolicy())
	ctx := context.Background()
	id := insertUser(t, pool, 48*time.Hour, true)
	_ = svc.Initialize(ctx, pool, id, nil)
	if _, err := pool.Exec(ctx, `
		INSERT INTO devices (id, user_id, platform, name) VALUES ($1, $2, 'ios', 'Test')`, newID(), id); err != nil {
		t.Fatal(err)
	}
	var deviceID string
	if err := pool.QueryRow(ctx, `SELECT id FROM devices WHERE user_id = $1`, id).Scan(&deviceID); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `
		INSERT INTO sessions (id, user_id, device_id) VALUES ($1, $2, $3)`, newID(), id, deviceID); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.ApplyAction(ctx, id, "block", "manual_block", "abuse", "admin", nil, ""); err != nil {
		t.Fatal(err)
	}
	var active int
	if err := pool.QueryRow(ctx, `
		SELECT count(*) FROM sessions WHERE user_id = $1 AND revoked_at IS NULL`, id).Scan(&active); err != nil {
		t.Fatal(err)
	}
	if active != 0 {
		t.Fatalf("%d sessions survived a block", active)
	}
	st, _ := svc.For(ctx, id)
	if st.Level != LevelBlocked {
		t.Fatalf("level after block = %s", st.Level)
	}
}
