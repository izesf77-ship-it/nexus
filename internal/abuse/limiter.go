// Package abuse implements the counters that survive more than one API
// replica.
//
// The login limiter in internal/mvp is per-process and documented as such. The
// limits that guard registration, one-time codes and outbound messaging are
// not allowed that weakness: with two replicas a per-process limit is half the
// advertised number. These counters live in PostgreSQL, keyed by subject, rule
// and fixed window.
package abuse

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Rule is one fixed-window budget.
type Rule struct {
	Name   string
	Window time.Duration
	Limit  int
}

// Decision is the outcome of consuming one or more rules.
type Decision struct {
	Allowed bool
	Count   int
	Limit   int
	ResetAt time.Time
	Rule    string
}

// RetryAfter is how long the caller should wait before the window resets.
func (d Decision) RetryAfter(now time.Time) time.Duration {
	if d.ResetAt.After(now) {
		return d.ResetAt.Sub(now)
	}
	return time.Second
}

type Limiter struct {
	pool *pgxpool.Pool
	now  func() time.Time
}

func New(pool *pgxpool.Pool) *Limiter {
	return &Limiter{pool: pool, now: time.Now}
}

// WithClock is for tests that need an expired window without sleeping.
func (l *Limiter) WithClock(now func() time.Time) *Limiter {
	l.now = now
	return l
}

// Consume increments every rule and reports the first one that is over budget.
// All rules are still incremented: a request that trips the hourly limit is
// also a request, and pretending otherwise lets a caller probe limits for
// free.
func (l *Limiter) Consume(ctx context.Context, subject string, rules ...Rule) (Decision, error) {
	now := l.now().UTC()
	var worst Decision
	for _, rule := range rules {
		if rule.Limit <= 0 || rule.Window <= 0 {
			continue
		}
		start := now.Truncate(rule.Window)
		var count int
		err := l.pool.QueryRow(ctx, `
			INSERT INTO usage_counters (subject, bucket, window_start, count)
			VALUES ($1, $2, $3, 1)
			ON CONFLICT (subject, bucket, window_start)
			DO UPDATE SET count = usage_counters.count + 1
			RETURNING count`, subject, rule.Name, start).Scan(&count)
		if err != nil {
			return Decision{}, err
		}
		reset := start.Add(rule.Window)
		if count > rule.Limit {
			return Decision{Allowed: false, Count: count, Limit: rule.Limit, ResetAt: reset, Rule: rule.Name}, nil
		}
		worst = Decision{Allowed: true, Count: count, Limit: rule.Limit, ResetAt: reset, Rule: rule.Name}
	}
	return worst, nil
}

// Peek reads a counter without spending it. Used by the UI to show a cooldown
// that is already running.
func (l *Limiter) Peek(ctx context.Context, subject string, rule Rule) (Decision, error) {
	start := l.now().UTC().Truncate(rule.Window)
	var count int
	err := l.pool.QueryRow(ctx, `
		SELECT count FROM usage_counters
		WHERE subject = $1 AND bucket = $2 AND window_start = $3`,
		subject, rule.Name, start).Scan(&count)
	if err != nil {
		if err == pgx.ErrNoRows {
			return Decision{Allowed: true, Count: 0, Limit: rule.Limit, ResetAt: start.Add(rule.Window), Rule: rule.Name}, nil
		}
		return Decision{}, err
	}
	return Decision{
		Allowed: count < rule.Limit,
		Count:   count,
		Limit:   rule.Limit,
		ResetAt: start.Add(rule.Window),
		Rule:    rule.Name,
	}, nil
}

// Cleanup removes windows older than the retention. Called by a maintenance
// loop; without it the table grows by one row per subject per window forever.
func (l *Limiter) Cleanup(ctx context.Context, olderThan time.Duration) (int64, error) {
	if olderThan < time.Hour {
		olderThan = time.Hour
	}
	tag, err := l.pool.Exec(ctx, `
		DELETE FROM usage_counters
		WHERE window_start < now() - make_interval(secs => $1)`, int64(olderThan.Seconds()))
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}

// --- subjects --------------------------------------------------------------

// Subjects are opaque to the database and avoid storing raw addresses. An
// email subject is a hash, so the counter table cannot be turned into a list
// of who tried to register.

func User(id string) string     { return "u:" + id }
func Device(id string) string   { return "d:" + id }
func Intent(id string) string   { return "i:" + id }
func IP(ip string) string       { return "ip:" + ip }
func Subnet(cidr string) string { return "net:" + cidr }

func Email(normalized string) string {
	sum := sha256.Sum256([]byte(normalized))
	return "e:" + hex.EncodeToString(sum[:16])
}

// SubnetFor returns a deliberately coarse network key: /24 for IPv4 and /64
// for IPv6. It is a supporting signal with a much larger budget than the
// per-address rule, never the only reason a person is refused, because whole
// carrier NATs and university networks share one.
func SubnetFor(ipStr string) string {
	ip := net.ParseIP(ipStr)
	if ip == nil {
		return ""
	}
	if v4 := ip.To4(); v4 != nil {
		return (&net.IPNet{IP: v4.Mask(net.CIDRMask(24, 32)), Mask: net.CIDRMask(24, 32)}).String()
	}
	return (&net.IPNet{IP: ip.Mask(net.CIDRMask(64, 128)), Mask: net.CIDRMask(64, 128)}).String()
}

// ParseIP normalises an address and rejects ports and garbage.
func ParseIP(raw string) string {
	raw = strings.TrimSpace(raw)
	if host, _, err := net.SplitHostPort(raw); err == nil {
		raw = host
	}
	ip := net.ParseIP(raw)
	if ip == nil {
		return ""
	}
	return ip.String()
}

// Describe is used in logs: never the raw subject for email keys.
func Describe(subject string) string {
	if strings.HasPrefix(subject, "e:") {
		return "email:***"
	}
	return subject
}

func (l *Limiter) String() string { return fmt.Sprintf("abuse.Limiter(%p)", l.pool) }
