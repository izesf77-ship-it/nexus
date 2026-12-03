package mvp

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
)

type Config struct {
	BlobDir   string
	PublicURL string
	Limits    Limits
}

type Server struct {
	pool     *pgxpool.Pool
	sessions *session.Service
	cfg      Config
	delivery *delivery.Engine
	hub      *delivery.Hub
	blobs    BlobStore
	limits   *attemptLimiter
	argon    *argonGate
}

func NewServer(pool *pgxpool.Pool, sessions *session.Service, cfg Config,
	eng *delivery.Engine, hub *delivery.Hub, blobs BlobStore) *Server {
	limits := cfg.Limits.withDefaults()
	cfg.Limits = limits
	return &Server{
		pool:     pool,
		sessions: sessions,
		cfg:      cfg,
		delivery: eng,
		hub:      hub,
		blobs:    blobs,
		limits:   newAttemptLimiter(limits),
		argon:    newArgonGate(limits.ArgonParallel),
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

// Register creates an account. The client keeps the account signing key; the
// server stores only its public part. The recovery key is generated on the
// device and never sent: the request carries a derived secret and the sealed
// account key, so the server can authenticate recovery without being able to
// perform it.
func (s *Server) Register(w http.ResponseWriter, r *http.Request) {
	var req registerRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	username := strings.ToLower(strings.TrimSpace(req.Username))
	if !usernameRe.MatchString(username) {
		writeError(w, http.StatusBadRequest, "invalid_username", "username must match ^[a-z][a-z0-9_]{4,31}$")
		return
	}
	if strings.TrimSpace(req.DisplayName) == "" || len(req.DisplayName) > 64 {
		writeError(w, http.StatusBadRequest, "invalid_request", "display_name is required (max 64)")
		return
	}
	pub, err := decodePubkey(req.AccountPublicKey)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_key", err.Error())
		return
	}

	// An account without an escrow is an account that dies with the phone. The
	// field is required rather than optional so that cannot happen by omission.
	if req.Recovery == nil || req.Recovery.Scheme != recoverySchemeHKDF {
		writeError(w, http.StatusBadRequest, "recovery_required",
			"recovery.scheme must be hkdf-v1 and an escrow must be provided")
		return
	}
	secret, err := decodeB64(req.Recovery.AuthSecret)
	if err != nil || len(secret) != 32 {
		writeError(w, http.StatusBadRequest, "invalid_request", "recovery.auth_secret must be 32 bytes base64")
		return
	}
	escrow, err := parseEscrow(req.Recovery.Escrow, pub)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_escrow", err.Error())
		return
	}

	// The expensive part is done before opening a transaction: holding a pool
	// connection through 64 MiB of Argon2 wastes the pool for no reason.
	salt := randomBytes(16)
	hash, err := s.hashSecret(r.Context(), secret, salt)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "busy", "server is busy, try again")
		return
	}
	userID := newULID()

	ctx := r.Context()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		INSERT INTO users (id, username, display_name, recovery_hash, recovery_salt, recovery_scheme, status)
		VALUES ($1, $2, $3, $4, $5, $6, 'active')`,
		userID, username, strings.TrimSpace(req.DisplayName), hash, salt, recoverySchemeHKDF); err != nil {
		if isUnique(err) {
			writeError(w, http.StatusConflict, "username_taken", "username is already taken")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "could not create account")
		return
	}
	if _, err := tx.Exec(ctx, `INSERT INTO account_keys (account_id, public_key) VALUES ($1, $2)`, userID, pub); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not store account key")
		return
	}
	if err := saveEscrow(ctx, tx, userID, escrow); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not store recovery escrow")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}
	s.sessions.Event(ctx, userID, "", "account_created", "info")
	writeJSON(w, http.StatusCreated, registerResponse{UserID: userID, Username: username})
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
	err := s.pool.QueryRow(ctx, `
		SELECT id, recovery_hash, recovery_salt FROM users
		WHERE lower(username) = $1 AND status = 'active' AND deleted_at IS NULL`, username).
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
	if err := s.verifyDeviceCertificate(ctx, userID, req.Device); err != nil {
		writeError(w, http.StatusForbidden, "invalid_certificate", err.Error())
		return
	}
	if err := s.upsertDevice(ctx, userID, req.Device); err != nil {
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

func (s *Server) upsertDevice(ctx context.Context, userID string, d devicePayload) error {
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
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var owner string
	var revoked *time.Time
	err = tx.QueryRow(ctx, `SELECT user_id, revoked_at FROM devices WHERE id = $1`, d.DeviceID).
		Scan(&owner, &revoked)
	switch {
	case isNoRows(err):
		if _, err := tx.Exec(ctx, `
			INSERT INTO devices (id, user_id, platform, name, last_seen_at)
			VALUES ($1, $2, $3, $4, now())`, d.DeviceID, userID, platform, name); err != nil {
			return err
		}
	case err != nil:
		return err
	case owner != userID:
		return fmt.Errorf("%w: device belongs to another account", ErrConflict)
	case revoked != nil:
		return fmt.Errorf("%w: device is revoked", ErrForbidden)
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO device_certificates (device_id, account_id, public_key, certificate, issued_at)
		VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (device_id) DO UPDATE SET public_key = EXCLUDED.public_key,
			certificate = EXCLUDED.certificate, issued_at = EXCLUDED.issued_at`,
		d.DeviceID, userID, mustDecode(d.PublicKey), mustDecodeSig(d.Certificate), d.IssuedAt); err != nil {
		if isUnique(err) {
			return fmt.Errorf("%w: public key already used by another device", ErrConflict)
		}
		return err
	}
	return tx.Commit(ctx)
}

// --- profile / discovery ---------------------------------------------------

type User struct {
	ID          string `json:"id"`
	Username    string `json:"username"`
	DisplayName string `json:"display_name"`
	Bio         string `json:"bio,omitempty"`
	CreatedAt   string `json:"created_at,omitempty"`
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

func (s *Server) loadUser(ctx context.Context, id string) (User, error) {
	var u User
	var created time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT id, coalesce(username, ''), display_name, coalesce(bio, ''), created_at
		FROM users WHERE id = $1 AND deleted_at IS NULL AND status = 'active'`, id).
		Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio, &created)
	if err != nil {
		return u, err
	}
	u.CreatedAt = created.UTC().Format(time.RFC3339)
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
	err := s.pool.QueryRow(r.Context(), `
		SELECT id, coalesce(username, ''), display_name, coalesce(bio, '')
		FROM users WHERE lower(username) = lower($1) AND deleted_at IS NULL AND status = 'active'`,
		r.PathValue("username")).Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, u)
}

func (s *Server) GetUser(w http.ResponseWriter, r *http.Request, _ session.Claims) {
	u, err := s.loadUser(r.Context(), r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	writeJSON(w, http.StatusOK, u)
}

func (s *Server) SearchUsers(w http.ResponseWriter, r *http.Request, _ session.Claims) {
	q := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("q")))
	if len(q) < 3 {
		writeJSON(w, http.StatusOK, []User{})
		return
	}
	rows, err := s.pool.Query(r.Context(), `
		SELECT id, coalesce(username, ''), display_name, coalesce(bio, '')
		FROM users
		WHERE deleted_at IS NULL AND status = 'active' AND lower(username) LIKE $1
		ORDER BY username LIMIT 20`, q+"%")
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "search failed")
		return
	}
	defer rows.Close()
	out := []User{}
	for rows.Next() {
		var u User
		if err := rows.Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "search failed")
			return
		}
		out = append(out, u)
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) UpdateMe(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		DisplayName string `json:"display_name"`
		Bio         string `json:"bio"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if len(req.DisplayName) == 0 || len(req.DisplayName) > 64 || len(req.Bio) > 512 {
		writeError(w, http.StatusBadRequest, "invalid_request", "display_name 1..64, bio <= 512")
		return
	}
	if _, err := s.pool.Exec(r.Context(), `
		UPDATE users SET display_name = $1, bio = $2, updated_at = now() WHERE id = $3`,
		req.DisplayName, req.Bio, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "update failed")
		return
	}
	u, _ := s.loadUser(r.Context(), c.UserID)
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
