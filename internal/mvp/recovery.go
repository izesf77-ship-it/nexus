package mvp

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgconn"

	"github.com/nexusgram/nexus/internal/email"
	"github.com/nexusgram/nexus/internal/session"
)

// Recovery escrow.
//
// The account signing key never leaves the device in the clear. At registration
// the client generates the recovery key, derives two independent secrets from it
// with HKDF, and uploads:
//
//	auth_secret = HKDF(key, "nexus-recovery-auth-v1|" + username, "nexus.auth.v1")
//	escrow      = ChaCha20-Poly1305(HKDF(key, salt, "nexus.escrow.v1"), seed || fingerprint)
//
// The server keeps Argon2id(auth_secret) and the sealed blob. It never sees the
// key, so it cannot open the blob, and a database leak yields neither the key nor
// a value that can be replayed against the login endpoint — Argon2id runs
// server-side, so the stored digest is not itself a credential.
//
// A new device fetches the blob by proving auth_secret, decrypts it locally and
// signs its own device certificate with the recovered account key. That is the
// whole point: before this existed the recovery key could not restore an account
// on hardware that had never held the private key.

const (
	recoverySchemeLegacy = "legacy"
	recoverySchemeHKDF   = "hkdf-v1"

	escrowVersion = 1
	escrowKDF     = "hkdf-sha256"
	escrowCipher  = "chacha20poly1305"

	recoveryTicketTTL = 5 * time.Minute
)

// escrowPayload is the wire form. Every binary field is base64 (standard,
// padded) so the blob survives JSON, logs and copy-paste without
// reinterpretation.
type escrowPayload struct {
	Version     int    `json:"version"`
	KDF         string `json:"kdf"`
	KDFSalt     string `json:"kdf_salt"`
	Cipher      string `json:"cipher"`
	Nonce       string `json:"nonce"`
	Ciphertext  string `json:"ciphertext"`
	Fingerprint string `json:"fingerprint"`
}

// escrowRecord is the validated, decoded form used by the storage layer.
type escrowRecord struct {
	Version     int
	KDF         string
	KDFSalt     []byte
	Cipher      string
	Nonce       []byte
	Ciphertext  []byte
	Fingerprint []byte
}

// parseEscrow validates a client-supplied blob. Sizes are bounded so the escrow
// table cannot be used as free object storage, and the fingerprint is checked
// against the account public key sent in the same request: an escrow that seals
// a different key would produce an account nobody can recover.
func parseEscrow(p escrowPayload, accountPub []byte) (escrowRecord, error) {
	if p.Version != escrowVersion {
		return escrowRecord{}, fmt.Errorf("%w: escrow version must be %d", ErrInvalid, escrowVersion)
	}
	if p.KDF != escrowKDF {
		return escrowRecord{}, fmt.Errorf("%w: unsupported kdf %q", ErrInvalid, p.KDF)
	}
	if p.Cipher != escrowCipher {
		return escrowRecord{}, fmt.Errorf("%w: unsupported cipher %q", ErrInvalid, p.Cipher)
	}
	salt, err := decodeB64(p.KDFSalt)
	if err != nil || len(salt) < 16 || len(salt) > 64 {
		return escrowRecord{}, fmt.Errorf("%w: kdf_salt must be 16..64 bytes base64", ErrInvalid)
	}
	nonce, err := decodeB64(p.Nonce)
	if err != nil || len(nonce) < 12 || len(nonce) > 24 {
		return escrowRecord{}, fmt.Errorf("%w: nonce must be 12..24 bytes base64", ErrInvalid)
	}
	ciphertext, err := decodeB64(p.Ciphertext)
	if err != nil || len(ciphertext) < 48 || len(ciphertext) > 512 {
		return escrowRecord{}, fmt.Errorf("%w: ciphertext must be 48..512 bytes base64", ErrInvalid)
	}
	fingerprint, err := decodeB64(p.Fingerprint)
	if err != nil || len(fingerprint) != sha256.Size {
		return escrowRecord{}, fmt.Errorf("%w: fingerprint must be 32 bytes base64", ErrInvalid)
	}
	sum := sha256.Sum256(accountPub)
	if !constantTimeEqual(sum[:], fingerprint) {
		return escrowRecord{}, fmt.Errorf("%w: escrow does not seal account_public_key", ErrInvalid)
	}
	return escrowRecord{
		Version:     p.Version,
		KDF:         p.KDF,
		KDFSalt:     salt,
		Cipher:      p.Cipher,
		Nonce:       nonce,
		Ciphertext:  ciphertext,
		Fingerprint: fingerprint,
	}, nil
}

func (e escrowRecord) payload() escrowPayload {
	return escrowPayload{
		Version:     e.Version,
		KDF:         e.KDF,
		KDFSalt:     base64.StdEncoding.EncodeToString(e.KDFSalt),
		Cipher:      e.Cipher,
		Nonce:       base64.StdEncoding.EncodeToString(e.Nonce),
		Ciphertext:  base64.StdEncoding.EncodeToString(e.Ciphertext),
		Fingerprint: base64.StdEncoding.EncodeToString(e.Fingerprint),
	}
}

func decodeB64(s string) ([]byte, error) {
	if s == "" {
		return nil, fmt.Errorf("%w: empty value", ErrInvalid)
	}
	if b, err := base64.StdEncoding.DecodeString(s); err == nil {
		return b, nil
	}
	return base64.RawURLEncoding.DecodeString(s)
}

// --- storage ---------------------------------------------------------------

// execer is the slice of pgx shared by *pgxpool.Pool and pgx.Tx, so the escrow
// write works both inside and outside a transaction.
type execer interface {
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
}

func saveEscrow(ctx context.Context, q execer, accountID string, e escrowRecord) error {
	_, err := q.Exec(ctx, `
		INSERT INTO recovery_escrows
			(account_id, version, kdf, kdf_salt, cipher, nonce, ciphertext, fingerprint, updated_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, now())
		ON CONFLICT (account_id) DO UPDATE SET
			version = EXCLUDED.version, kdf = EXCLUDED.kdf, kdf_salt = EXCLUDED.kdf_salt,
			cipher = EXCLUDED.cipher, nonce = EXCLUDED.nonce,
			ciphertext = EXCLUDED.ciphertext, fingerprint = EXCLUDED.fingerprint,
			updated_at = now()`,
		accountID, e.Version, e.KDF, e.KDFSalt, e.Cipher, e.Nonce, e.Ciphertext, e.Fingerprint)
	return err
}

func (s *Server) loadEscrow(ctx context.Context, accountID string) (escrowRecord, time.Time, error) {
	var e escrowRecord
	var updated time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT version, kdf, kdf_salt, cipher, nonce, ciphertext, fingerprint, updated_at
		FROM recovery_escrows WHERE account_id = $1`, accountID).
		Scan(&e.Version, &e.KDF, &e.KDFSalt, &e.Cipher, &e.Nonce, &e.Ciphertext, &e.Fingerprint, &updated)
	return e, updated, err
}

// --- handlers --------------------------------------------------------------

type fetchEscrowRequest struct {
	Username   string `json:"username"`
	AuthSecret string `json:"auth_secret"`
}

type fetchEscrowResponse struct {
	Ticket    string        `json:"ticket"`
	ExpiresIn int           `json:"expires_in"`
	AccountID string        `json:"account_id"`
	Escrow    escrowPayload `json:"escrow"`
}

// FetchEscrow hands the sealed account key to a device that proved knowledge of
// the recovery key. It is unauthenticated by design — a new device has no session
// yet — so it is the most attractive endpoint to guess against and is rate
// limited per (address, username) as well as per address.
func (s *Server) FetchEscrow(w http.ResponseWriter, r *http.Request) {
	var req fetchEscrowRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	username := strings.ToLower(strings.TrimSpace(req.Username))
	secret, err := decodeB64(req.AuthSecret)
	if err != nil || len(secret) != 32 {
		writeError(w, http.StatusBadRequest, "invalid_request", "auth_secret must be 32 bytes base64")
		return
	}
	if !s.limits.allow(limitRecovery, clientIP(r), username) {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts",
			"too many recovery attempts, try again later")
		return
	}

	ctx := r.Context()
	var userID, scheme string
	var hash, salt []byte
	err = s.pool.QueryRow(ctx, `
		SELECT id, recovery_scheme, coalesce(recovery_hash, ''::bytea), recovery_salt
		FROM users
		WHERE lower(username) = $1 AND status = 'active' AND deleted_at IS NULL`, username).
		Scan(&userID, &scheme, &hash, &salt)
	if isNoRows(err) {
		writeError(w, http.StatusUnauthorized, "invalid_credentials", "unknown username or recovery key")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	// Accounts created before the escrow keep the raw-key login path. They get
	// the same generic answer as a wrong secret, so this endpoint stays silent
	// about which usernames are old.
	if scheme != recoverySchemeHKDF || len(hash) == 0 {
		writeError(w, http.StatusUnauthorized, "invalid_credentials", "unknown username or recovery key")
		return
	}
	ok, err := s.verifySecret(ctx, secret, hash, salt)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "busy", "server is busy, try again")
		return
	}
	if !ok {
		s.sessions.Event(ctx, userID, "", "recovery_failed", "warning")
		writeError(w, http.StatusUnauthorized, "invalid_credentials", "unknown username or recovery key")
		return
	}
	escrow, _, err := s.loadEscrow(ctx, userID)
	if isNoRows(err) {
		writeError(w, http.StatusConflict, "no_escrow", "this account has no recovery escrow")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	ticket, err := s.issueRecoveryTicket(ctx, userID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not issue ticket")
		return
	}
	s.sessions.Event(ctx, userID, "", "recovery_fetched", "info")
	writeJSON(w, http.StatusOK, fetchEscrowResponse{
		Ticket:    ticket,
		ExpiresIn: int(recoveryTicketTTL.Seconds()),
		AccountID: userID,
		Escrow:    escrow.payload(),
	})
}

func (s *Server) issueRecoveryTicket(ctx context.Context, accountID string) (string, error) {
	token := base64.RawURLEncoding.EncodeToString(randomBytes(32))
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO recovery_tickets (id, account_id, token_hash, expires_at)
		VALUES ($1, $2, $3, $4)`,
		newULID(), accountID, hashToken(token), time.Now().Add(recoveryTicketTTL)); err != nil {
		return "", err
	}
	return token, nil
}

// consumeRecoveryTicket burns a ticket. One use only: the receipt is worth
// exactly one login, and a replay must not mint a second session.
func (s *Server) consumeRecoveryTicket(ctx context.Context, accountID, token string) error {
	if token == "" {
		return ErrUnauthorized
	}
	tag, err := s.pool.Exec(ctx, `
		UPDATE recovery_tickets SET used_at = now()
		WHERE token_hash = $1 AND account_id = $2 AND used_at IS NULL AND expires_at > now()`,
		hashToken(token), accountID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return ErrUnauthorized
	}
	return nil
}

// RotateRecovery replaces the recovery key and its escrow. It requires the
// current credential: a stolen session alone must not be able to lock the owner
// out of their own account.
func (s *Server) RotateRecovery(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		CurrentAuthSecret  string        `json:"current_auth_secret"`
		CurrentRecoveryKey string        `json:"current_recovery_key"`
		AuthSecret         string        `json:"auth_secret"`
		Escrow             escrowPayload `json:"escrow"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ctx := r.Context()
	var hash, salt []byte
	if err := s.pool.QueryRow(ctx, `
		SELECT coalesce(recovery_hash, ''::bytea), recovery_salt FROM users WHERE id = $1`,
		c.UserID).Scan(&hash, &salt); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	proved := false
	switch {
	case req.CurrentAuthSecret != "":
		if current, err := decodeB64(req.CurrentAuthSecret); err == nil && len(current) == 32 {
			proved, err = s.verifySecret(ctx, current, hash, salt)
			if err != nil {
				writeError(w, http.StatusServiceUnavailable, "busy", "server is busy, try again")
				return
			}
		}
	case req.CurrentRecoveryKey != "":
		var err error
		proved, err = s.verifySecret(ctx, []byte(req.CurrentRecoveryKey), hash, salt)
		if err != nil {
			writeError(w, http.StatusServiceUnavailable, "busy", "server is busy, try again")
			return
		}
	}
	if !proved {
		writeError(w, http.StatusForbidden, "invalid_credentials", "current recovery key does not match")
		return
	}

	secret, err := decodeB64(req.AuthSecret)
	if err != nil || len(secret) != 32 {
		writeError(w, http.StatusBadRequest, "invalid_request", "auth_secret must be 32 bytes base64")
		return
	}
	var pub []byte
	if err := s.pool.QueryRow(ctx, `SELECT public_key FROM account_keys WHERE account_id = $1`, c.UserID).
		Scan(&pub); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "account key")
		return
	}
	escrow, err := parseEscrow(req.Escrow, pub)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_escrow", err.Error())
		return
	}
	newSalt := randomBytes(16)
	newHash, err := s.hashSecret(ctx, secret, newSalt)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "busy", "server is busy, try again")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		UPDATE users SET recovery_hash = $1, recovery_salt = $2, recovery_scheme = $3, updated_at = now()
		WHERE id = $4`, newHash, newSalt, recoverySchemeHKDF, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := saveEscrow(ctx, tx, c.UserID, escrow); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	// Tickets issued against the previous key must not survive it.
	if _, err := tx.Exec(ctx, `
		UPDATE recovery_tickets SET used_at = now()
		WHERE account_id = $1 AND used_at IS NULL`, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}
	s.sessions.Event(ctx, c.UserID, c.DeviceID, "recovery_rotated", "warning")
	_ = s.EmitSystemEvent(ctx, c.UserID, SystemEvent{
		Kind:   EventRecoveryRotated,
		Title:  "Ключ восстановления перевыпущен",
		Body:   "Старый ключ больше не действует. Сохраните новый — без него доступ не восстановить.",
		Action: &SystemAction{Type: "security", Label: "Открыть безопасность"},
		Dedupe: "recovery-rotated:" + newULID(),
	})
	if addr := s.userEmail(ctx, c.UserID); addr != "" {
		s.queueMail(email.SecurityChanged(addr, "Ключ восстановления перевыпущен", time.Now()))
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// RecoveryStatus tells Settings what is actually true, so the screen can say
// "восстановление настроено" only when a blob exists.
func (s *Server) RecoveryStatus(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var scheme string
	if err := s.pool.QueryRow(r.Context(), `SELECT recovery_scheme FROM users WHERE id = $1`, c.UserID).
		Scan(&scheme); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	out := map[string]any{"scheme": scheme, "has_escrow": false}
	if escrow, updated, err := s.loadEscrow(r.Context(), c.UserID); err == nil {
		out["has_escrow"] = true
		out["updated_at"] = updated.UTC().Format(time.RFC3339)
		out["fingerprint"] = base64.StdEncoding.EncodeToString(escrow.Fingerprint)
	}
	writeJSON(w, http.StatusOK, out)
}

// --- helpers ---------------------------------------------------------------

// verifySecret applies Argon2id to a candidate secret and compares in constant
// time. The Argon2 call is the expensive part of every login, so it runs behind
// the argon gate: a hundred parallel requests must queue, not allocate six
// gigabytes.
func (s *Server) verifySecret(ctx context.Context, secret, hash, salt []byte) (bool, error) {
	if len(hash) == 0 || len(salt) == 0 {
		return false, nil
	}
	got, err := s.hashSecret(ctx, secret, salt)
	if err != nil {
		return false, err
	}
	return constantTimeEqual(got, hash), nil
}

func (s *Server) hashSecret(ctx context.Context, secret, salt []byte) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if err := s.argon.acquire(ctx); err != nil {
		return nil, err
	}
	defer s.argon.release()
	return argonHash(string(secret), salt), nil
}

// clientIP prefers the first hop of X-Forwarded-For, because the API sits behind
// a TLS terminator in production and RemoteAddr would otherwise be the proxy for
// every request.
func clientIP(r *http.Request) string {
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		first, _, _ := strings.Cut(xff, ",")
		if first = strings.TrimSpace(first); first != "" {
			return first
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}
