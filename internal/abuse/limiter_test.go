package abuse

import (
	"context"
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
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	if _, err := pool.Exec(context.Background(), `TRUNCATE usage_counters`); err != nil {
		t.Fatal(err)
	}
	return pool
}

func TestConsumeFixedWindow(t *testing.T) {
	pool := testPool(t)
	l := New(pool)
	ctx := context.Background()
	rule := Rule{Name: "test:hour", Window: time.Hour, Limit: 3}

	for i := 1; i <= 3; i++ {
		d, err := l.Consume(ctx, "u:one", rule)
		if err != nil {
			t.Fatal(err)
		}
		if !d.Allowed || d.Count != i {
			t.Fatalf("attempt %d: %+v", i, d)
		}
	}
	d, err := l.Consume(ctx, "u:one", rule)
	if err != nil {
		t.Fatal(err)
	}
	if d.Allowed || d.Count != 4 || d.Limit != 3 {
		t.Fatalf("over limit: %+v", d)
	}
	if d.RetryAfter(time.Now()) <= 0 {
		t.Fatal("no retry window")
	}
}

func TestConsumeSeparateSubjectsAndWindows(t *testing.T) {
	pool := testPool(t)
	l := New(pool)
	ctx := context.Background()
	rule := Rule{Name: "test:ten", Window: 10 * time.Minute, Limit: 1}

	if d, _ := l.Consume(ctx, "u:a", rule); !d.Allowed {
		t.Fatal("first subject refused")
	}
	if d, _ := l.Consume(ctx, "u:b", rule); !d.Allowed {
		t.Fatal("second subject shares the first budget")
	}
	if d, _ := l.Consume(ctx, "u:a", rule); d.Allowed {
		t.Fatal("same subject got a second attempt")
	}

	// Moving the clock to the next window resets the count.
	base := time.Now()
	l.WithClock(func() time.Time { return base.Add(11 * time.Minute) })
	if d, _ := l.Consume(ctx, "u:a", rule); !d.Allowed {
		t.Fatal("new window did not reset")
	}
}

func TestPeekDoesNotSpend(t *testing.T) {
	pool := testPool(t)
	l := New(pool)
	ctx := context.Background()
	rule := Rule{Name: "test:peek", Window: time.Hour, Limit: 2}

	d, err := l.Peek(ctx, "u:peek", rule)
	if err != nil {
		t.Fatal(err)
	}
	if !d.Allowed || d.Count != 0 {
		t.Fatalf("peek on empty: %+v", d)
	}
	_, _ = l.Consume(ctx, "u:peek", rule)
	d, _ = l.Peek(ctx, "u:peek", rule)
	if d.Count != 1 {
		t.Fatalf("peek spent or miscounted: %+v", d)
	}
}

func TestCleanupRemovesOldWindows(t *testing.T) {
	pool := testPool(t)
	l := New(pool)
	ctx := context.Background()
	base := time.Now().Add(-72 * time.Hour)
	l.WithClock(func() time.Time { return base })
	if _, err := l.Consume(ctx, "u:old", Rule{Name: "test:old", Window: time.Hour, Limit: 1}); err != nil {
		t.Fatal(err)
	}
	l.WithClock(time.Now)
	n, err := l.Cleanup(ctx, 24*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	if n != 1 {
		t.Fatalf("cleanup removed %d rows", n)
	}
}

func TestSubnetFor(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"192.0.2.44", "192.0.2.0/24"},
		{"2001:db8:1:2:3:4:5:6", "2001:db8:1:2::/64"},
		{"not-an-ip", ""},
	} {
		if got := SubnetFor(tc.in); got != tc.want {
			t.Fatalf("SubnetFor(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
	if ParseIP("192.0.2.1:443") != "192.0.2.1" {
		t.Fatal("port not stripped")
	}
	if Email("a@b.com") == Email("c@d.com") {
		t.Fatal("email subjects collide")
	}
	if Email("a@b.com") == "a@b.com" {
		t.Fatal("email subject is not hashed")
	}
}
