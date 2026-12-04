package trust

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// State is the public shape of a trust decision. Score stays internal.
type State struct {
	Level           Level      `json:"level"`
	Score           int        `json:"-"`
	ReasonCode      string     `json:"reason_code,omitempty"`
	Reason          string     `json:"reason,omitempty"`
	Limits          Limits     `json:"limits"`
	RestrictedUntil *time.Time `json:"restricted_until,omitempty"`
	Appealable      bool       `json:"appealable"`
	Manual          bool       `json:"-"`
}

type Service struct {
	pool   *pgxpool.Pool
	policy Policy
	now    func() time.Time
	// cacheTTL keeps a busy conversation from recomputing five aggregates per
	// message. A violation marks the row stale immediately.
	cacheTTL time.Duration
}

func New(pool *pgxpool.Pool, policy Policy) *Service {
	return &Service{pool: pool, policy: policy, now: time.Now, cacheTTL: 60 * time.Second}
}

func (s *Service) Policy() Policy { return s.policy }

func (s *Service) WithClock(now func() time.Time) *Service {
	s.now = now
	return s
}

type execer interface {
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
}

// Initialize creates the trust row for a new account. Signals are facts the
// registration path already knows (disposable mailbox, attestation result).
func (s *Service) Initialize(ctx context.Context, q execer, userID string, signals map[string]any) error {
	if signals == nil {
		signals = map[string]any{}
	}
	raw, err := json.Marshal(signals)
	if err != nil {
		return err
	}
	_, err = q.Exec(ctx, `
		INSERT INTO account_trust (user_id, score, level, signals, reason_code, reason)
		VALUES ($1, 30, 'new', $2, 'new_account', $3)
		ON CONFLICT (user_id) DO NOTHING`,
		userID, raw, reasonText("new_account", ""))
	return err
}

type row struct {
	createdAt       time.Time
	emailVerifiedAt *time.Time
	status          string
	score           int
	level           Level
	manualLevel     *Level
	signals         map[string]any
	reasonCode      string
	reason          string
	restrictedUntil *time.Time
	updatedAt       time.Time
	exists          bool
}

func (s *Service) load(ctx context.Context, userID string) (row, error) {
	var r row
	var manual, code, reason, trustID *string
	var raw []byte
	err := s.pool.QueryRow(ctx, `
		SELECT u.created_at, u.email_verified_at, u.status,
		       coalesce(t.score, 0), coalesce(t.level, 'new'), t.manual_level,
		       coalesce(t.signals, '{}'::jsonb), t.reason_code, t.reason,
		       t.restricted_until, coalesce(t.updated_at, to_timestamp(0)), t.user_id
		FROM users u
		LEFT JOIN account_trust t ON t.user_id = u.id
		WHERE u.id = $1 AND u.deleted_at IS NULL`, userID).
		Scan(&r.createdAt, &r.emailVerifiedAt, &r.status,
			&r.score, &r.level, &manual, &raw, &code, &reason, &r.restrictedUntil, &r.updatedAt, &trustID)
	if err == pgx.ErrNoRows {
		return r, err
	}
	if err != nil {
		return r, err
	}
	r.exists = trustID != nil
	if manual != nil {
		l := Level(*manual)
		r.manualLevel = &l
	}
	if code != nil {
		r.reasonCode = *code
	}
	if reason != nil {
		r.reason = *reason
	}
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &r.signals)
	}
	if r.signals == nil {
		r.signals = map[string]any{}
	}
	return r, nil
}

// For returns the effective state, recomputing it if the cached row is older
// than the TTL. A missing row is treated as a new account, except for accounts
// that predate this system: those are grandfathered so a migration omission
// cannot silently throttle them.
func (s *Service) For(ctx context.Context, userID string) (State, error) {
	r, err := s.load(ctx, userID)
	if err == pgx.ErrNoRows {
		return State{}, fmt.Errorf("trust: user %s not found", userID)
	}
	if err != nil {
		return State{}, err
	}
	now := s.now()
	if !r.exists {
		return s.initializeLegacy(ctx, userID, r)
	}
	if now.Sub(r.updatedAt) < s.cacheTTL && !s.expired(r, now) {
		return s.stateOf(r), nil
	}
	return s.Recompute(ctx, userID)
}

func (s *Service) expired(r row, now time.Time) bool {
	return r.manualLevel != nil && *r.manualLevel == LevelRestricted &&
		r.restrictedUntil != nil && now.After(*r.restrictedUntil)
}

func (s *Service) initializeLegacy(ctx context.Context, userID string, r row) (State, error) {
	level, score := LevelNew, 30
	reason := "new_account"
	if s.now().Sub(r.createdAt) > 7*24*time.Hour {
		level, score, reason = LevelNormal, 60, "legacy_account"
	}
	raw, _ := json.Marshal(map[string]any{"grandfathered": level == LevelNormal})
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO account_trust (user_id, score, level, signals, reason_code, reason)
		VALUES ($1, $2, $3, $4, $5, $6)
		ON CONFLICT (user_id) DO NOTHING`,
		userID, score, level, raw, reason, reasonText(reason, "")); err != nil {
		return State{}, err
	}
	return s.For(ctx, userID)
}

// Recompute reads the facts, writes the result and returns the effective
// state. It never overrides a manual moderation level except to expire a
// timed restriction.
func (s *Service) Recompute(ctx context.Context, userID string) (State, error) {
	r, err := s.load(ctx, userID)
	if err != nil {
		return State{}, err
	}
	now := s.now()

	manual := r.manualLevel
	until := r.restrictedUntil
	if manual != nil && *manual == LevelRestricted && until != nil && now.After(*until) {
		manual, until = nil, nil
	}

	var upheld, violations int
	window := s.policy.ReportWindowHours
	if window <= 0 {
		window = 24 * 90
	}
	// An accepted appeal forgives the reports that led to it. Reports upheld
	// after that moment still count, so this is not a permanent immunity.
	since := time.Time{}
	if raw, ok := r.signals["appeal_granted_at"].(string); ok {
		if parsed, err := time.Parse(time.RFC3339, raw); err == nil {
			since = parsed
		}
	}
	if err := s.pool.QueryRow(ctx, `
		SELECT count(*) FROM reports
		WHERE target_user_id = $1 AND status = 'upheld'
		  AND coalesce(reviewed_at, created_at) > now() - make_interval(hours => $2)
		  AND coalesce(reviewed_at, created_at) > $3`,
		userID, window, since).Scan(&upheld); err != nil {
		return State{}, err
	}
	if err := s.pool.QueryRow(ctx, `
		SELECT count(*) FROM security_events
		WHERE user_id = $1
		  AND kind IN ('rate_limited_message','rate_limited_chat','rate_limited_contact','otp_abuse')
		  AND created_at > now() - interval '7 days'`, userID).Scan(&violations); err != nil {
		return State{}, err
	}

	verified := r.emailVerifiedAt != nil
	grandfathered, _ := r.signals["grandfathered"].(bool)
	attested, _ := r.signals["attestation"].(bool)
	disposable, _ := r.signals["disposable"].(bool)

	score := 30
	if verified {
		score += 20
	}
	days := int(now.Sub(r.createdAt).Hours() / 24)
	if days > 15 {
		days = 15
	}
	if days > 0 {
		score += days
	}
	if attested {
		score += 10
	}
	if disposable {
		score -= 10
	}
	score -= 20 * upheld
	if violations > 5 {
		violations = 5
	}
	score -= 5 * violations
	if grandfathered && score < 60 {
		score = 60
	}
	if score < 0 {
		score = 0
	}
	if score > 100 {
		score = 100
	}

	level := LevelNew
	reason := "new_account"
	switch {
	case r.status == "suspended":
		level, reason = LevelBlocked, "account_suspended"
	case manual != nil:
		level = *manual
		switch level {
		case LevelBlocked:
			reason = "manual_block"
		case LevelRestricted:
			reason = "manual_restrict"
		case LevelNormal:
			reason = "manual_normal"
		default:
			reason = "manual_new"
		}
	case upheld >= s.policy.MaxUpheldReports && s.policy.MaxUpheldReports > 0:
		level, reason = LevelRestricted, "reports_upheld"
	case score < s.policy.RestrictedScore:
		level, reason = LevelRestricted, "low_trust"
	case now.Sub(r.createdAt) < s.policy.NewAccountAge && !grandfathered:
		level, reason = LevelNew, "new_account"
	case score < s.policy.NormalScore && !grandfathered:
		level, reason = LevelNew, "low_trust"
	default:
		level, reason = LevelNormal, "established"
	}

	signals, _ := json.Marshal(r.signals)
	if _, err := s.pool.Exec(ctx, `
		UPDATE account_trust SET
			score = $2, level = $3, manual_level = $4, signals = $5,
			reason_code = $6, reason = $7, restricted_until = $8, updated_at = now()
		WHERE user_id = $1`,
		userID, score, level, manual, signals, reason, reasonText(reason, r.reason), until); err != nil {
		return State{}, err
	}

	r.score, r.level, r.manualLevel, r.reasonCode = score, level, manual, reason
	r.restrictedUntil = until
	return s.stateOf(r), nil
}

func (s *Service) stateOf(r row) State {
	st := State{
		Level:           r.level,
		Score:           r.score,
		ReasonCode:      r.reasonCode,
		Reason:          reasonText(r.reasonCode, r.reason),
		Limits:          s.policy.LimitsFor(r.level),
		RestrictedUntil: r.restrictedUntil,
		Manual:          r.manualLevel != nil,
	}
	if st.Level == LevelRestricted || st.Level == LevelBlocked {
		st.Appealable = true
	}
	return st
}

// RecordViolation writes an audit event and makes the cached trust row stale,
// so the next request sees the new fact without paying for a recompute here.
func (s *Service) RecordViolation(ctx context.Context, userID, deviceID, kind string) {
	if userID == "" {
		return
	}
	_, _ = s.pool.Exec(ctx, `
		INSERT INTO security_events (user_id, device_id, kind, severity)
		VALUES ($1, nullif($2, ''), $3, 'warning')`, userID, deviceID, kind)
	_, _ = s.pool.Exec(ctx, `
		UPDATE account_trust SET updated_at = now() - interval '10 minutes' WHERE user_id = $1`, userID)
}

// SetSignals merges facts into the trust row without touching the level.
func (s *Service) SetSignals(ctx context.Context, userID string, values map[string]any) error {
	raw, err := json.Marshal(values)
	if err != nil {
		return err
	}
	_, err = s.pool.Exec(ctx, `
		INSERT INTO account_trust (user_id, score, level, signals, reason_code, reason)
		VALUES ($1, 30, 'new', $2, 'new_account', $3)
		ON CONFLICT (user_id) DO UPDATE SET signals = account_trust.signals || $2::jsonb,
			updated_at = now() - interval '10 minutes'`,
		userID, raw, reasonText("new_account", ""))
	return err
}

// Action is a moderation decision. It is stored, not just applied, so a person
// can see what happened and appeal it.
type Action struct {
	ID        string     `json:"id"`
	UserID    string     `json:"user_id"`
	Action    string     `json:"action"`
	Reason    string     `json:"reason_code"`
	Note      string     `json:"note,omitempty"`
	Actor     string     `json:"actor"`
	StartsAt  time.Time  `json:"starts_at"`
	EndsAt    *time.Time `json:"ends_at,omitempty"`
	CreatedAt time.Time  `json:"created_at"`
	RevokedAt *time.Time `json:"revoked_at,omitempty"`
}

// ApplyAction records a moderation action and updates the manual level in one
// transaction. Blocking also revokes every session: a blocked account must not
// keep using a token minted before the decision.
func (s *Service) ApplyAction(ctx context.Context, userID, action, reasonCode, note, actor string, until *time.Time, reportID string) (Action, error) {
	if userID == "" || action == "" {
		return Action{}, fmt.Errorf("trust: action requires user and kind")
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return Action{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	id := newID()
	var report *string
	if reportID != "" {
		report = &reportID
	}
	var ends *time.Time
	if until != nil {
		ends = until
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO moderation_actions (id, user_id, action, reason_code, note, actor, report_id, starts_at, ends_at)
		VALUES ($1, $2, $3, $4, nullif($5, ''), $6, $7, now(), $8)`,
		id, userID, action, reasonCode, note, actor, report, ends); err != nil {
		return Action{}, err
	}

	var manual any
	switch action {
	case "restrict":
		manual = string(LevelRestricted)
	case "block":
		manual = string(LevelBlocked)
	case "unblock", "clear":
		manual = nil
	case "warn":
		manual = nil
	}
	if action == "unblock" || action == "clear" {
		if _, err := tx.Exec(ctx, `
			UPDATE account_trust SET manual_level = NULL, restricted_until = NULL, updated_at = now()
			WHERE user_id = $1`, userID); err != nil {
			return Action{}, err
		}
	} else if manual != nil {
		if _, err := tx.Exec(ctx, `
			INSERT INTO account_trust (user_id, score, level, manual_level, signals, reason_code, reason, restricted_until)
			VALUES ($1, 30, $2, $2, '{}'::jsonb, $3, $4, $5)
			ON CONFLICT (user_id) DO UPDATE SET manual_level = $2, restricted_until = $5,
				reason_code = $3, reason = $4, updated_at = now()`,
			userID, manual, reasonCode, note, ends); err != nil {
			return Action{}, err
		}
	}
	if action == "block" {
		if _, err := tx.Exec(ctx, `
			UPDATE sessions SET revoked_at = now(), revoked_reason = 'account_blocked'
			WHERE user_id = $1 AND revoked_at IS NULL`, userID); err != nil {
			return Action{}, err
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return Action{}, err
	}
	_, _ = s.Recompute(ctx, userID)
	_, _ = s.pool.Exec(ctx, `
		INSERT INTO security_events (user_id, kind, severity, metadata)
		VALUES ($1, 'moderation_action', 'warning', jsonb_build_object('action', $2::text, 'reason', $3::text))`,
		userID, action, reasonCode)

	return Action{ID: id, UserID: userID, Action: action, Reason: reasonCode, Note: note,
		Actor: actor, StartsAt: s.now(), EndsAt: ends}, nil
}

// RevokeAction is the "appeal accepted" path. It does not delete history; it
// marks the decision as revoked and clears the manual level if no other active
// block or restriction remains.
func (s *Service) RevokeAction(ctx context.Context, actionID, resolution string) error {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var userID string
	if err := tx.QueryRow(ctx, `
		UPDATE moderation_actions SET revoked_at = now()
		WHERE id = $1 AND revoked_at IS NULL RETURNING user_id`, actionID).Scan(&userID); err != nil {
		return err
	}
	var remaining int
	if err := tx.QueryRow(ctx, `
		SELECT count(*) FROM moderation_actions
		WHERE user_id = $1 AND revoked_at IS NULL AND action IN ('restrict','block')`, userID).Scan(&remaining); err != nil {
		return err
	}
	if remaining == 0 {
		if _, err := tx.Exec(ctx, `
			UPDATE account_trust SET manual_level = NULL, restricted_until = NULL,
				signals = signals || jsonb_build_object('appeal_granted_at', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')),
				updated_at = now()
			WHERE user_id = $1`, userID); err != nil {
			return err
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	_, _ = s.Recompute(ctx, userID)
	return nil
}

// ActiveRestriction returns the action a person should see and appeal.
func (s *Service) ActiveRestriction(ctx context.Context, userID string) (*Action, error) {
	var a Action
	var note *string
	var ends, revoked *time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT id, user_id, action, reason_code, note, actor, starts_at, ends_at, created_at, revoked_at
		FROM moderation_actions
		WHERE user_id = $1 AND revoked_at IS NULL AND action IN ('restrict','block')
		ORDER BY created_at DESC LIMIT 1`, userID).
		Scan(&a.ID, &a.UserID, &a.Action, &a.Reason, &note, &a.Actor, &a.StartsAt, &ends, &a.CreatedAt, &revoked)
	if err != nil {
		return nil, err
	}
	if note != nil {
		a.Note = *note
	}
	if ends != nil {
		a.EndsAt = ends
	}
	return &a, nil
}

func reasonText(code, fallback string) string {
	switch code {
	case "new_account":
		return "Аккаунт создан недавно, поэтому действуют стартовые лимиты."
	case "legacy_account":
		return "Аккаунт создан до введения проверки email."
	case "established":
		return ""
	case "reports_upheld":
		return "Есть подтверждённые модератором жалобы на этот аккаунт."
	case "low_trust":
		return "Действия аккаунта похожи на автоматические, поэтому лимиты снижены."
	case "manual_restrict":
		if fallback != "" {
			return fallback
		}
		return "Аккаунт ограничен модератором."
	case "manual_block":
		if fallback != "" {
			return fallback
		}
		return "Аккаунт заблокирован модератором."
	case "manual_normal":
		return "Ограничения сняты модератором."
	case "account_suspended":
		return "Аккаунт приостановлен."
	case "rate_limit":
		return "Слишком много действий за короткое время."
	default:
		return fallback
	}
}

func newID() string {
	const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	var raw [16]byte
	ms := uint64(time.Now().UnixMilli())
	raw[0] = byte(ms >> 40)
	raw[1] = byte(ms >> 32)
	raw[2] = byte(ms >> 24)
	raw[3] = byte(ms >> 16)
	raw[4] = byte(ms >> 8)
	raw[5] = byte(ms)
	if _, err := rand.Read(raw[6:]); err != nil {
		panic("trust: crypto/rand: " + err.Error())
	}
	out := make([]byte, 26)
	ts := ms
	for i := 9; i >= 0; i-- {
		out[i] = alphabet[ts&31]
		ts >>= 5
	}
	hi := uint64(0)
	for i := 0; i < 8; i++ {
		hi = hi<<8 | uint64(raw[6+i])
	}
	lo := uint64(raw[14])<<8 | uint64(raw[15])
	for i := 25; i >= 10; i-- {
		out[i] = alphabet[lo&31]
		lo = (lo >> 5) | (hi&31)<<11
		hi >>= 5
	}
	return string(out)
}
