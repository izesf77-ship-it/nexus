package mvp

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/attestation"
	"github.com/nexusgram/nexus/internal/captcha"
	"github.com/nexusgram/nexus/internal/email"
	"github.com/nexusgram/nexus/internal/geoip"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/push"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

type Config struct {
	BlobDir   string
	PublicURL string
	Limits    Limits

	// Email delivery. A nil provider means "not configured": registration
	// refuses to start instead of claiming a letter was sent.
	Email       email.Provider
	EmailStatus email.Status

	// OTPPepper keys the HMAC around one-time codes. It must survive restarts,
	// otherwise every pending code becomes invalid.
	OTPPepper []byte

	Policy      trust.Policy
	AdminToken  string
	Captcha     captcha.Verifier
	Attestation attestation.Verifier

	// GeoIP resolves an approximate place for a sign-in. The default is
	// "unknown", which the letters and cards render as an omitted line.
	GeoIP geoip.Resolver

	// SyncMail sends security letters on the caller's goroutine. Tests use it
	// to assert on the mailbox without waiting for a worker; production queues
	// them so a slow SMTP server never delays a login.
	SyncMail bool
}

type Server struct {
	pool     *pgxpool.Pool
	sessions *session.Service
	cfg      Config
	delivery *delivery.Engine
	hub      *delivery.Hub
	// presence is process-local by design: online means "has a live socket on
	// this process", and the database only holds last_seen_at / privacy.
	presence *PresenceHub
	// callRingTimeout is how long an outgoing call may stay unanswered before
	// it becomes 'missed'. A field, not a constant, so tests can compress it.
	callRingTimeout time.Duration
	// mlsCommitSlots bounds concurrent serialized MLS commit sends; see
	// mls_commit.go.
	mlsCommitSlots chan struct{}
	// push is optional: without APNs/FCM credentials the dispatcher is
	// disabled and messages/calls still work. nil keeps old tests unchanged.
	push   *push.Service
	blobs  BlobStore
	limits *attemptLimiter
	argon  *argonGate

	mail        email.Provider
	mailStatus  email.Status
	otpPepper   []byte
	abuse       *abuse.Limiter
	trust       *trust.Service
	policy      trust.Policy
	captcha     captcha.Verifier
	attestation attestation.Verifier
	adminToken  string
	geo         geoip.Resolver
	syncMail    bool
	mailCh      chan email.Message
}

func NewServer(pool *pgxpool.Pool, sessions *session.Service, cfg Config,
	eng *delivery.Engine, hub *delivery.Hub, blobs BlobStore) *Server {
	limits := cfg.Limits.withDefaults()
	cfg.Limits = limits
	if cfg.Email == nil {
		cfg.Email = email.Disabled{}
	}
	if cfg.EmailStatus.Provider == "" {
		cfg.EmailStatus = email.StatusOf(cfg.Email)
	}
	if len(cfg.OTPPepper) == 0 {
		// A random pepper keeps tests and single-process development working.
		// Production passes NEXUS_OTP_PEPPER so a restart does not invalidate
		// codes that are already in flight.
		cfg.OTPPepper = randomBytes(32)
	}
	if cfg.Policy.Levels == nil {
		cfg.Policy = trust.DefaultPolicy()
	}
	if cfg.Captcha == nil {
		cfg.Captcha = captcha.Disabled{}
	}
	if cfg.Attestation == nil {
		cfg.Attestation = attestation.None{}
	}
	if cfg.GeoIP == nil {
		cfg.GeoIP = geoip.None{}
	}
	return &Server{
		pool:            pool,
		sessions:        sessions,
		cfg:             cfg,
		delivery:        eng,
		hub:             hub,
		presence:        NewPresenceHub(),
		callRingTimeout: defaultCallRingingTimeout,
		mlsCommitSlots:  make(chan struct{}, mlsCommitSlotsFor(pool.Config().MaxConns)),
		blobs:           blobs,
		limits:          newAttemptLimiter(limits),
		argon:           newArgonGate(limits.ArgonParallel),
		mail:            cfg.Email,
		mailStatus:      cfg.EmailStatus,
		otpPepper:       cfg.OTPPepper,
		abuse:           abuse.New(pool),
		trust:           trust.New(pool, cfg.Policy),
		policy:          cfg.Policy,
		captcha:         cfg.Captcha,
		attestation:     cfg.Attestation,
		adminToken:      cfg.AdminToken,
		geo:             cfg.GeoIP,
		syncMail:        cfg.SyncMail,
		mailCh:          make(chan email.Message, 64),
	}
}

func (s *Server) Pool() *pgxpool.Pool { return s.pool }

// --- context ---------------------------------------------------------------

type ctxKey string

const claimsKey ctxKey = "claims"

func claimsFrom(ctx context.Context) (session.Claims, bool) {
	c, ok := ctx.Value(claimsKey).(session.Claims)
	return c, ok
}

func (s *Server) auth(next func(http.ResponseWriter, *http.Request, session.Claims)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		header := r.Header.Get("Authorization")
		token, ok := strings.CutPrefix(header, "Bearer ")
		if !ok || token == "" {
			writeError(w, http.StatusUnauthorized, "unauthorized", "missing bearer token")
			return
		}
		claims, err := s.sessions.Introspect(r.Context(), token)
		if err != nil {
			writeError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired token")
			return
		}
		if dev := r.Header.Get("X-Device-Id"); dev != "" && dev != claims.DeviceID {
			writeError(w, http.StatusForbidden, "forbidden", "token is bound to another device")
			return
		}
		next(w, r.WithContext(context.WithValue(r.Context(), claimsKey, claims)), claims)
	}
}

// --- accounts --------------------------------------------------------------

var usernameRe = regexp.MustCompile(`^[a-z][a-z0-9_]{4,31}$`)

type registerRequest struct {
	Username         string         `json:"username"`
	DisplayName      string         `json:"display_name"`
	AccountPublicKey string         `json:"account_public_key"`
	Recovery         *recoverySetup `json:"recovery"`
}

// recoverySetup carries the two things the server is allowed to know about the
// recovery key: a derived secret it can hash, and a blob it cannot open.
type recoverySetup struct {
	Scheme     string        `json:"scheme"`
	AuthSecret string        `json:"auth_secret"`
	Escrow     escrowPayload `json:"escrow"`
}

type registerResponse struct {
	UserID   string `json:"user_id"`
	Username string `json:"username"`
}

// Register is the pre-email endpoint. It is closed rather than kept as a
// second way in: an account created here would have no proven mailbox, and
// two registration paths would drift apart. Existing accounts are unaffected —
// they log in through /v1/auth/login as before.
func (s *Server) Register(w http.ResponseWriter, r *http.Request) {
	writeError(w, http.StatusGone, "email_required",
		"registration now requires email verification; use POST /v1/registrations")
}

type devicePayload struct {
	DeviceID    string `json:"device_id"`
	PublicKey   string `json:"public_key"`
	Certificate string `json:"certificate"`
	IssuedAt    string `json:"issued_at"`
	Platform    string `json:"platform"`
	Name        string `json:"name"`
}

type loginRequest struct {
	Username string `json:"username"`
	// Exactly one credential is required. recovery_key is the pre-escrow path
	// kept for accounts created before build 1901; auth_secret is the derived
	// secret of a client-generated key; recovery_ticket is the receipt from
	// /v1/recovery/fetch, which already paid for the Argon2 verification.
	RecoveryKey    string        `json:"recovery_key"`
	AuthSecret     string        `json:"auth_secret"`
	RecoveryTicket string        `json:"recovery_ticket"`
	Device         devicePayload `json:"device"`
}

type loginResponse struct {
	User   User           `json:"user"`
	Device Device         `json:"device"`
	Tokens session.Tokens `json:"tokens"`
}

// Login verifies the recovery credential and the device certificate, then
// creates a session bound to the device.
func (s *Server) Login(w http.ResponseWriter, r *http.Request) {
	var req loginRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ctx := r.Context()
	username := strings.ToLower(strings.TrimSpace(req.Username))
	if !s.limits.allow(limitLogin, clientIP(r), username) {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts", "too many sign-in attempts, try again later")
		return
	}
	var userID string
	var hash, salt []byte
	// recovery_hash IS NOT NULL also excludes the official account, which has
	// no credential at all: there is no path through this endpoint that could
	// ever authenticate as NEXUS.
	err := s.pool.QueryRow(ctx, `
		SELECT id, recovery_hash, recovery_salt FROM users
		WHERE lower(username) = $1 AND status = 'active' AND deleted_at IS NULL
		  AND NOT is_system AND recovery_hash IS NOT NULL`, username).
		Scan(&userID, &hash, &salt)
	if isNoRows(err) {
		writeError(w, http.StatusUnauthorized, "invalid_credentials", "unknown username or recovery key")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	authorised, err := s.authoriseRecovery(ctx, req, userID, hash, salt)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "busy", "server is busy, try again")
		return
	}
	if !authorised {
		s.sessions.Event(ctx, userID, "", "login_failed", "warning")
		writeError(w, http.StatusUnauthorized, "invalid_credentials", "unknown username or recovery key")
		return
	}
	// A blocked account can still prove its key; it just cannot use it. The
	// check runs after verification so it is not a cheap way to probe which
	// usernames are blocked.
	if st, err := s.trust.For(ctx, userID); err == nil && st.Level == trust.LevelBlocked {
		s.sessions.Event(ctx, userID, "", "login_blocked", "warning")
		writeError(w, http.StatusForbidden, "account_blocked", "this account is blocked")
		return
	}
	if err := s.verifyDeviceCertificate(ctx, userID, req.Device); err != nil {
		writeError(w, http.StatusForbidden, "invalid_certificate", err.Error())
		return
	}
	created, err := s.upsertDevice(ctx, userID, req.Device)
	if err != nil {
		status := http.StatusInternalServerError
		if err == ErrConflict {
			status = http.StatusConflict
		}
		writeError(w, status, "device_error", err.Error())
		return
	}
	tokens, err := s.sessions.Create(ctx, userID, req.Device.DeviceID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not create session")
		return
	}
	s.sessions.Event(ctx, userID, req.Device.DeviceID, "login_success", "info")
	s.announceLogin(ctx, r, userID, req, tokens.SessionID, created)
	user, _ := s.loadUser(ctx, userID)
	writeJSON(w, http.StatusOK, loginResponse{
		User:   user,
		Device: Device{ID: req.Device.DeviceID, Name: req.Device.Name, Platform: req.Device.Platform},
		Tokens: tokens,
	})
}

// authoriseRecovery checks whichever credential the client presented. The ticket
// path exists so a recovering device does not pay for Argon2 twice: the fetch
// that handed it the escrow already proved the secret.
func (s *Server) authoriseRecovery(ctx context.Context, req loginRequest, userID string, hash, salt []byte) (bool, error) {
	switch {
	case req.RecoveryTicket != "":
		if err := s.consumeRecoveryTicket(ctx, userID, req.RecoveryTicket); err != nil {
			return false, nil
		}
		return true, nil
	case req.AuthSecret != "":
		secret, err := decodeB64(req.AuthSecret)
		if err != nil || len(secret) != 32 {
			return false, nil
		}
		return s.verifySecret(ctx, secret, hash, salt)
	case req.RecoveryKey != "":
		// Legacy accounts hashed the key itself. New accounts hash a derived
		// secret, so a raw key never matches them and this path is harmless.
		return s.verifySecret(ctx, []byte(req.RecoveryKey), hash, salt)
	default:
		return false, nil
	}
}

func (s *Server) verifyDeviceCertificate(ctx context.Context, userID string, d devicePayload) error {
	if d.DeviceID == "" || d.PublicKey == "" || d.Certificate == "" || d.IssuedAt == "" {
		return fmt.Errorf("%w: device certificate is incomplete", ErrInvalid)
	}
	if !isULID(d.DeviceID) {
		return fmt.Errorf("%w: device_id must be a ULID", ErrInvalid)
	}
	if _, err := time.Parse(time.RFC3339, d.IssuedAt); err != nil {
		return fmt.Errorf("%w: issued_at must be RFC3339", ErrInvalid)
	}
	if _, err := decodePubkey(d.PublicKey); err != nil {
		return err
	}
	sig, err := decodeSig(d.Certificate)
	if err != nil {
		return err
	}
	var accountPub []byte
	if err := s.pool.QueryRow(ctx, `SELECT public_key FROM account_keys WHERE account_id = $1`, userID).Scan(&accountPub); err != nil {
		return fmt.Errorf("%w: account key not found", ErrInvalid)
	}
	msg := DeviceCertMessage(userID, d.DeviceID, d.PublicKey, d.IssuedAt)
	if !ed25519.Verify(ed25519.PublicKey(accountPub), msg, sig) {
		return fmt.Errorf("%w: certificate signature is invalid", ErrUnauthorized)
	}
	return nil
}

// announceLogin turns a successful sign-in into the notification the product
// promises: a card in the NEXUS chat, and a letter for a device the account
// has not seen before. It never fails the login.
func (s *Server) announceLogin(ctx context.Context, r *http.Request, userID string,
	req loginRequest, sessionID string, newDevice bool) {
	addr := s.userEmail(ctx, userID)
	ip := clientIP(r)
	recovered := req.RecoveryTicket != "" || req.RecoveryKey != ""
	if recovered {
		s.notifyRecovered(ctx, userID, addr, req.Device.Name, req.Device.Platform, ip, sessionID)
		return
	}
	if !newDevice {
		return
	}
	// The first device of an account is the phone that just registered; a
	// "new device" warning for it would be noise at the worst moment.
	var others int
	if err := s.pool.QueryRow(ctx,
		`SELECT count(*) FROM devices WHERE user_id = $1 AND id <> $2`,
		userID, req.Device.DeviceID).Scan(&others); err != nil || others == 0 {
		return
	}
	s.notifyNewDevice(ctx, userID, addr, req.Device.Name, req.Device.Platform, ip, sessionID)
}

func (s *Server) upsertDevice(ctx context.Context, userID string, d devicePayload) (bool, error) {
	platform := d.Platform
	if platform != "ios" && platform != "android" && platform != "web" && platform != "desktop" {
		platform = "ios"
	}
	name := strings.TrimSpace(d.Name)
	if name == "" {
		name = "NEXUS device"
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var owner string
	var revoked *time.Time
	created := false
	err = tx.QueryRow(ctx, `SELECT user_id, revoked_at FROM devices WHERE id = $1`, d.DeviceID).
		Scan(&owner, &revoked)
	switch {
	case isNoRows(err):
		if _, err := tx.Exec(ctx, `
			INSERT INTO devices (id, user_id, platform, name, last_seen_at)
			VALUES ($1, $2, $3, $4, now())`, d.DeviceID, userID, platform, name); err != nil {
			return false, err
		}
		created = true
	case err != nil:
		return false, err
	case owner != userID:
		return false, fmt.Errorf("%w: device belongs to another account", ErrConflict)
	case revoked != nil:
		return false, fmt.Errorf("%w: device is revoked", ErrForbidden)
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO device_certificates (device_id, account_id, public_key, certificate, issued_at)
		VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (device_id) DO UPDATE SET public_key = EXCLUDED.public_key,
			certificate = EXCLUDED.certificate, issued_at = EXCLUDED.issued_at`,
		d.DeviceID, userID, mustDecode(d.PublicKey), mustDecodeSig(d.Certificate), d.IssuedAt); err != nil {
		if isUnique(err) {
			return false, fmt.Errorf("%w: public key already used by another device", ErrConflict)
		}
		return false, err
	}
	if err := tx.Commit(ctx); err != nil {
		return false, err
	}
	return created, nil
}

// --- profile / discovery ---------------------------------------------------

type User struct {
	ID          string `json:"id"`
	Username    string `json:"username"`
	DisplayName string `json:"display_name"`
	Bio         string `json:"bio,omitempty"`
	// AvatarURL is a relative path to the public media endpoint. Empty means
	// the account has no photo and the client should draw initials instead.
	AvatarURL string `json:"avatar_url,omitempty"`
	CreatedAt string `json:"created_at,omitempty"`
	// Official — это системный аккаунт NEXUS, а не «любой с галочкой».
	// Клиент по нему скрывает композер и рисует карточки, поэтому путать его
	// с подтверждённым человеком нельзя.
	Official bool `json:"official,omitempty"`
	// Verified — галочка подтверждённого аккаунта. Выдаётся оператором через
	// cmd/nexus-verify, у системного аккаунта стоит всегда.
	Verified bool `json:"verified,omitempty"`
	// Blocked is relative to the caller: true when the caller has blocked
	// this user. It is never exposed on public lookups.
	Blocked bool `json:"blocked,omitempty"`
}

type Device struct {
	ID         string `json:"id"`
	DeviceID   string `json:"device_id,omitempty"`
	Name       string `json:"name"`
	Platform   string `json:"platform"`
	CreatedAt  string `json:"created_at,omitempty"`
	LastSeenAt string `json:"last_seen_at,omitempty"`
	RevokedAt  string `json:"revoked_at,omitempty"`
	Trusted    bool   `json:"trusted"`
}

// avatarPath turns the stored media id into the URL the client fetches. The
// media endpoint is public, which is exactly what a profile photo is; keeping
// the path relative means the same payload works from any host.
func avatarPath(id *string) string {
	if id == nil || *id == "" {
		return ""
	}
	return "/v1/feed/media/" + *id
}

func (s *Server) loadUser(ctx context.Context, id string) (User, error) {
	var u User
	var created time.Time
	var avatar *string
	err := s.pool.QueryRow(ctx, `
		SELECT id, coalesce(username, ''), display_name, coalesce(bio, ''), created_at, verified,
		       is_system, avatar_media_id
		FROM users WHERE id = $1 AND deleted_at IS NULL AND status = 'active'`, id).
		Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio, &created, &u.Verified, &u.Official, &avatar)
	if err != nil {
		return u, err
	}
	u.CreatedAt = created.UTC().Format(time.RFC3339)
	u.AvatarURL = avatarPath(avatar)
	return u, nil
}

func (s *Server) GetMe(w http.ResponseWriter, r *http.Request, c session.Claims) {
	u, err := s.loadUser(r.Context(), c.UserID)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	writeJSON(w, http.StatusOK, u)
}

// LookupUsername resolves a public username to the account id before login.
func (s *Server) LookupUsername(w http.ResponseWriter, r *http.Request) {
	var u User
	var avatar *string
	err := s.pool.QueryRow(r.Context(), `
		SELECT id, coalesce(username, ''), display_name, coalesce(bio, ''), avatar_media_id
		FROM users WHERE lower(username) = lower($1) AND deleted_at IS NULL AND status = 'active'`,
		r.PathValue("username")).Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio, &avatar)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	u.AvatarURL = avatarPath(avatar)
	writeJSON(w, http.StatusOK, u)
}

func (s *Server) GetUser(w http.ResponseWriter, r *http.Request, c session.Claims) {
	u, err := s.loadUser(r.Context(), r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	if u.ID != c.UserID {
		_ = s.pool.QueryRow(r.Context(), `
			SELECT EXISTS(SELECT 1 FROM blocks WHERE owner_id = $1 AND user_id = $2)`,
			c.UserID, u.ID).Scan(&u.Blocked)
	}
	writeJSON(w, http.StatusOK, u)
}

func (s *Server) SearchUsers(w http.ResponseWriter, r *http.Request, _ session.Claims) {
	q := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("q")))
	if len(q) < 3 {
		writeJSON(w, http.StatusOK, []User{})
		return
	}
	// The official account is not a person to chat with; it is reachable only
	// through the system chat the server creates.
	rows, err := s.pool.Query(r.Context(), `
		SELECT id, coalesce(username, ''), display_name, coalesce(bio, ''), verified, is_system,
		       avatar_media_id
		FROM users
		WHERE deleted_at IS NULL AND status = 'active' AND NOT is_system
		  AND lower(username) LIKE $1
		ORDER BY username LIMIT 20`, q+"%")
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "search failed")
		return
	}
	defer rows.Close()
	out := []User{}
	for rows.Next() {
		var u User
		var avatar *string
		if err := rows.Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio, &u.Verified, &u.Official, &avatar); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "search failed")
			return
		}
		u.AvatarURL = avatarPath(avatar)
		out = append(out, u)
	}
	writeJSON(w, http.StatusOK, out)
}

// usernameChangeRe is stricter than the registration rule on purpose: a handle
// is a public address, and "a_b", "a-b" and "a.b" are three different people
// pretending to be the same name. New handles are letters only, at least four
// characters. Accounts created before this rule keep their legacy handle until
// they choose to change it.
var usernameChangeRe = regexp.MustCompile(`^[a-z]{4,32}$`)

// UpdateMe changes the parts of the profile the person owns: name, bio, handle
// and photo. Every field is optional, so a client that only knows about the
// name cannot erase the bio by omission. avatar_media_id accepts a media id or
// null; null removes the photo.
func (s *Server) UpdateMe(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		DisplayName *string         `json:"display_name"`
		Bio         *string         `json:"bio"`
		Username    *string         `json:"username"`
		Avatar      json.RawMessage `json:"avatar_media_id"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.DisplayName == nil && req.Bio == nil && req.Username == nil && len(req.Avatar) == 0 {
		writeError(w, http.StatusBadRequest, "invalid_request", "nothing to update")
		return
	}

	var displayName, bio *string
	if req.DisplayName != nil {
		value := strings.TrimSpace(*req.DisplayName)
		if len(value) == 0 || len(value) > 64 {
			writeError(w, http.StatusBadRequest, "invalid_request", "display_name 1..64")
			return
		}
		displayName = &value
	}
	if req.Bio != nil {
		value := strings.TrimSpace(*req.Bio)
		if len(value) > 512 {
			writeError(w, http.StatusBadRequest, "invalid_request", "bio <= 512")
			return
		}
		bio = &value
	}

	ctx := r.Context()
	var username *string
	if req.Username != nil {
		value := strings.ToLower(strings.TrimSpace(*req.Username))
		var current string
		if err := s.pool.QueryRow(ctx, `SELECT coalesce(username, '') FROM users WHERE id = $1`, c.UserID).
			Scan(&current); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if value != strings.ToLower(current) {
			if !usernameChangeRe.MatchString(value) {
				writeError(w, http.StatusBadRequest, "invalid_username",
					"username must be 4..32 latin letters, without _ - . or spaces")
				return
			}
			if isReservedUsername(value) {
				writeError(w, http.StatusConflict, "username_reserved", "this username is reserved")
				return
			}
			var taken bool
			if err := s.pool.QueryRow(ctx, `
				SELECT EXISTS(SELECT 1 FROM users WHERE lower(username) = $1 AND id <> $2)`,
				value, c.UserID).Scan(&taken); err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			}
			if taken {
				writeError(w, http.StatusConflict, "username_taken", "username is already taken")
				return
			}
			// A handle is an identity: five changes a day is already a lot.
			dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
				abuse.Rule{Name: "profile:username:day", Window: 24 * time.Hour, Limit: 5})
			if err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			}
			if !dec.Allowed {
				writeLimit(w, dec, "too many username changes, try tomorrow")
				return
			}
			username = &value
		}
	}

	avatarSet := false
	var avatarID *string
	if len(req.Avatar) > 0 {
		avatarSet = true
		if !bytes.Equal(bytes.TrimSpace(req.Avatar), []byte("null")) {
			var id string
			if err := json.Unmarshal(req.Avatar, &id); err != nil || id == "" {
				writeError(w, http.StatusBadRequest, "invalid_avatar", "avatar_media_id must be a media id or null")
				return
			}
			var kind, status string
			err := s.pool.QueryRow(ctx, `
				SELECT kind, status FROM feed_media WHERE id = $1 AND owner_id = $2`,
				id, c.UserID).Scan(&kind, &status)
			if err != nil || kind != "image" || status != "ready" {
				writeError(w, http.StatusBadRequest, "invalid_avatar", "avatar must be an image you uploaded")
				return
			}
			avatarID = &id
		}
	}

	if _, err := s.pool.Exec(ctx, `
		UPDATE users SET
			display_name = COALESCE($1::text, display_name),
			bio = COALESCE($2::text, bio),
			username = COALESCE($3::text, username),
			username_changed_at = CASE WHEN $3::text IS NULL THEN username_changed_at ELSE now() END,
			avatar_media_id = CASE WHEN $4 THEN COALESCE($5::text,profile_photo_ids[1]) ELSE avatar_media_id END,
            profile_photo_ids = CASE WHEN NOT $4 THEN profile_photo_ids
                WHEN $5::text IS NULL THEN profile_photo_ids[2:]
                ELSE array_remove(profile_photo_ids,$5::text) END,
			updated_at = now()
		WHERE id = $6`,
		displayName, bio, username, avatarSet, avatarID, c.UserID); err != nil {
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) {
			switch pgErr.Code {
			case "23505":
				writeError(w, http.StatusConflict, "username_taken", "username is already taken")
				return
			case "23514":
				writeError(w, http.StatusConflict, "username_reserved", "this username is reserved")
				return
			}
		}
		writeError(w, http.StatusInternalServerError, "internal", "update failed")
		return
	}
	u, err := s.loadUser(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "update failed")
		return
	}
	writeJSON(w, http.StatusOK, u)
}

// --- devices ---------------------------------------------------------------

func (s *Server) ListDevices(w http.ResponseWriter, r *http.Request, c session.Claims) {
	rows, err := s.pool.Query(r.Context(), `
		SELECT d.id, d.name, d.platform, d.created_at, d.last_seen_at, d.revoked_at,
		       (dc.revoked_at IS NULL AND dc.device_id IS NOT NULL) AS trusted
		FROM devices d LEFT JOIN device_certificates dc ON dc.device_id = d.id
		WHERE d.user_id = $1 ORDER BY d.created_at`, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	out := []Device{}
	for rows.Next() {
		var d Device
		var created time.Time
		var lastSeen, revoked *time.Time
		if err := rows.Scan(&d.ID, &d.Name, &d.Platform, &created, &lastSeen, &revoked, &d.Trusted); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		d.CreatedAt = created.UTC().Format(time.RFC3339)
		if lastSeen != nil {
			d.LastSeenAt = lastSeen.UTC().Format(time.RFC3339)
		}
		if revoked != nil {
			d.RevokedAt = revoked.UTC().Format(time.RFC3339)
		}
		out = append(out, d)
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) RenameDevice(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Name string `json:"name"`
	}
	if err := decodeJSON(r, &req); err != nil || strings.TrimSpace(req.Name) == "" || len(req.Name) > 64 {
		writeError(w, http.StatusBadRequest, "invalid_request", "name is required (max 64)")
		return
	}
	tag, err := s.pool.Exec(r.Context(), `
		UPDATE devices SET name = $1 WHERE id = $2 AND user_id = $3`,
		strings.TrimSpace(req.Name), r.PathValue("id"), c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 0 {
		writeError(w, http.StatusNotFound, "not_found", "device not found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) RevokeDevice(w http.ResponseWriter, r *http.Request, c session.Claims) {
	deviceID := r.PathValue("id")
	var req struct {
		IssuedAt  string `json:"issued_at"`
		Signature string `json:"signature"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if _, err := time.Parse(time.RFC3339, req.IssuedAt); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "issued_at must be RFC3339")
		return
	}
	sig, err := decodeSig(req.Signature)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_signature", err.Error())
		return
	}
	var accountPub []byte
	if err := s.pool.QueryRow(r.Context(), `SELECT public_key FROM account_keys WHERE account_id = $1`, c.UserID).Scan(&accountPub); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "account key")
		return
	}
	msg := []byte("nexus-revoke-v1|" + c.UserID + "|" + deviceID + "|" + req.IssuedAt)
	if !ed25519.Verify(ed25519.PublicKey(accountPub), msg, sig) {
		writeError(w, http.StatusForbidden, "invalid_signature", "revocation is not signed by the account key")
		return
	}
	ctx := r.Context()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	tag, err := tx.Exec(ctx, `
		UPDATE devices SET revoked_at = now() WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL`,
		deviceID, c.UserID)
	if err != nil || tag.RowsAffected() == 0 {
		writeError(w, http.StatusNotFound, "not_found", "device not found or already revoked")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE device_certificates SET revoked_at = now(), revocation = $1 WHERE device_id = $2`,
		sig, deviceID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE sessions SET revoked_at = now(), revoked_reason = 'device_revoked'
		WHERE device_id = $1 AND revoked_at IS NULL`, deviceID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}
	s.sessions.Event(ctx, c.UserID, deviceID, "device_revoked", "warning")
	var deviceName string
	_ = s.pool.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, deviceID).Scan(&deviceName)
	s.notifySessionsRevoked(ctx, c.UserID, s.userEmail(ctx, c.UserID), deviceName, EventDeviceRevoked, deviceID)
	writeJSON(w, http.StatusOK, map[string]string{"status": "revoked"})
}

// --- helpers ---------------------------------------------------------------

func decodeJSON(r *http.Request, dst any) error {
	dec := json.NewDecoder(io.LimitReader(r.Body, 1<<20))
	dec.DisallowUnknownFields()
	return dec.Decode(dst)
}

func mustDecode(s string) []byte {
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		b, _ = base64.RawURLEncoding.DecodeString(s)
	}
	return b
}

func mustDecodeSig(s string) []byte {
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		b, _ = base64.RawURLEncoding.DecodeString(s)
	}
	return b
}

func isULID(s string) bool {
	if len(s) != 26 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'H') || (c >= 'J' && c <= 'K') ||
			(c >= 'M' && c <= 'N') || (c >= 'P' && c <= 'T') || (c >= 'V' && c <= 'Z')) {
			return false
		}
	}
	return true
}

func isUnique(err error) bool {
	return err != nil && strings.Contains(err.Error(), "23505")
}
