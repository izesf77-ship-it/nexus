package mvp

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/attestation"
	"github.com/nexusgram/nexus/internal/email"
	"github.com/nexusgram/nexus/internal/identity"
	"github.com/nexusgram/nexus/internal/session"
)

// Email identity and registration.
//
// The account is not created when the form is submitted. It is created when the
// code sent to the mailbox is verified, in one transaction that also burns the
// intent. A registration that is abandoned halfway holds neither a username nor
// an email address, and two people racing for the same mailbox are decided by
// the unique index rather than by timing.

const (
	registrationTTL         = 15 * time.Minute
	registrationResendDelay = 60 * time.Second
	registrationMaxSends    = 5
	emailChangeTTL          = 15 * time.Minute
	emailChangeResendDelay  = 60 * time.Second
	emailChangeMaxSends     = 5
	registrationMaxAttempts = identity.OTPAttempts
	attestationChallengeTTL = 5 * time.Minute
)

var (
	ruleSignupEmailHour = abuse.Rule{Name: "signup:email:hour", Window: time.Hour, Limit: 3}
	ruleSignupEmailDay  = abuse.Rule{Name: "signup:email:day", Window: 24 * time.Hour, Limit: 10}
	ruleSignupIPHour    = abuse.Rule{Name: "signup:ip:hour", Window: time.Hour, Limit: 10}
	ruleSignupIPDay     = abuse.Rule{Name: "signup:ip:day", Window: 24 * time.Hour, Limit: 40}
	ruleSignupNetHour   = abuse.Rule{Name: "signup:net:hour", Window: time.Hour, Limit: 30}
	ruleSignupNetDay    = abuse.Rule{Name: "signup:net:day", Window: 24 * time.Hour, Limit: 100}
	ruleSignupDeviceDay = abuse.Rule{Name: "signup:device:day", Window: 24 * time.Hour, Limit: 3}
	ruleResendEmailHour = abuse.Rule{Name: "otp:resend:email:hour", Window: time.Hour, Limit: 5}
	ruleResendIPHour    = abuse.Rule{Name: "otp:resend:ip:hour", Window: time.Hour, Limit: 10}
	ruleVerifyIPHour    = abuse.Rule{Name: "otp:verify:ip:hour", Window: time.Hour, Limit: 30}
	ruleChangeHour      = abuse.Rule{Name: "emailchange:hour", Window: time.Hour, Limit: 3}
	ruleChangeDay       = abuse.Rule{Name: "emailchange:day", Window: 24 * time.Hour, Limit: 5}
	ruleChallengeIPHour = abuse.Rule{Name: "attestation:ip:hour", Window: time.Hour, Limit: 60}
)

type registrationDevice struct {
	DeviceID   string `json:"device_id"`
	Platform   string `json:"platform"`
	Name       string `json:"name"`
	AppVersion string `json:"app_version"`
}

type attestationPayload struct {
	Platform  string `json:"platform"`
	Token     string `json:"token"`
	KeyID     string `json:"key_id"`
	Challenge string `json:"challenge"`
}

type registrationStartRequest struct {
	Email            string              `json:"email"`
	Username         string              `json:"username"`
	DisplayName      string              `json:"display_name"`
	AccountPublicKey string              `json:"account_public_key"`
	Recovery         *recoverySetup      `json:"recovery"`
	Device           registrationDevice  `json:"device"`
	Attestation      *attestationPayload `json:"attestation"`
	CaptchaToken     string              `json:"captcha_token"`
}

type registrationStartResponse struct {
	IntentID    string `json:"intent_id"`
	EmailMasked string `json:"email_masked"`
	ExpiresIn   int    `json:"expires_in"`
	ResendAfter int    `json:"resend_after"`
	Delivery    string `json:"delivery"`
}

// StartRegistration validates the form, sends a code and stores the intent.
// The response is the same whether the address is free or already belongs to
// an account: the difference is only in the letter the mailbox owner receives.
func (s *Server) StartRegistration(w http.ResponseWriter, r *http.Request) {
	if !s.mailStatus.Configured {
		writeError(w, http.StatusServiceUnavailable, "email_unavailable",
			"email delivery is not configured on this server")
		return
	}
	var req registrationStartRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	addr, err := identity.Parse(req.Email)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_email", err.Error())
		return
	}
	username := strings.ToLower(strings.TrimSpace(req.Username))
	if !usernameRe.MatchString(username) {
		writeError(w, http.StatusBadRequest, "invalid_username", "username must match ^[a-z][a-z0-9_]{4,31}$")
		return
	}
	// The official account owns its name. The database enforces this too, but
	// a person who asks for "nexus" deserves a clear answer, not a 500.
	if isReservedUsername(username) {
		writeError(w, http.StatusConflict, "username_reserved", "this username is reserved")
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
	if req.Device.DeviceID == "" || !isULID(req.Device.DeviceID) {
		writeError(w, http.StatusBadRequest, "invalid_request", "device.device_id must be a ULID")
		return
	}
	platform := req.Device.Platform
	if platform != "ios" && platform != "android" && platform != "web" && platform != "desktop" {
		platform = "ios"
	}

	ip := abuse.ParseIP(clientIP(r))
	if ip == "" {
		ip = "0.0.0.0"
	}
	net := abuse.SubnetFor(ip)
	ctx := r.Context()

	// Limits are consumed before the expensive hash and before any mail. The
	// order matters: an attacker must not be able to make the server do work
	// for free.
	dec, err := s.abuse.Consume(ctx, abuse.Email(addr.Normalized),
		ruleSignupEmailHour, ruleSignupEmailDay)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		writeLimit(w, dec, "too many registration attempts for this address")
		return
	}
	dec, err = s.abuse.Consume(ctx, abuse.IP(ip), ruleSignupIPHour, ruleSignupIPDay)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		writeLimit(w, dec, "too many registration attempts from this network")
		return
	}
	if net != "" {
		dec, err = s.abuse.Consume(ctx, abuse.Subnet(net), ruleSignupNetHour, ruleSignupNetDay)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if !dec.Allowed {
			writeLimit(w, dec, "too many registration attempts from this network")
			return
		}
	}
	dec, err = s.abuse.Consume(ctx, abuse.Device(req.Device.DeviceID), ruleSignupDeviceDay)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		writeLimit(w, dec, "too many accounts created from this device")
		return
	}

	// Usernames are public, so saying "taken" reveals nothing that search does
	// not. Emails are not public, so the answer about an email is always the
	// same.
	var usernameTaken bool
	if err := s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM users WHERE lower(username) = $1)`,
		username).Scan(&usernameTaken); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if usernameTaken {
		writeError(w, http.StatusConflict, "username_taken", "username is already taken")
		return
	}

	var existingEmail, addressBlocked bool
	if err := s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM users WHERE email_normalized = $1)`,
		addr.Normalized).Scan(&existingEmail); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !existingEmail {
		// An address released by a blocked account cannot immediately become a
		// new account. This is ban evasion, not a new person.
		if err := s.pool.QueryRow(ctx, `
			SELECT EXISTS (
				SELECT 1 FROM email_history h
				JOIN users u ON u.id = h.user_id
				LEFT JOIN account_trust t ON t.user_id = u.id
				WHERE h.email_normalized = $1
				  AND h.released_at > now() - interval '30 days'
				  AND (u.status = 'suspended' OR t.level = 'blocked'))`,
			addr.Normalized).Scan(&addressBlocked); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}

	// Risk-based challenge. The trigger depends only on facts the caller can
	// already see (the domain is a known throwaway), never on whether the
	// address exists, so it cannot become an enumeration oracle.
	risk := 0
	if identity.IsDisposable(addr.Domain) {
		risk += 40
	}
	if s.captcha.Enabled() && risk >= 30 {
		if err := s.captcha.Verify(ctx, req.CaptchaToken, ip); err != nil {
			writeError(w, http.StatusBadRequest, "captcha_failed", "complete the challenge and try again")
			return
		}
	}

	attestationKind, attestationOK, err := s.verifyAttestation(ctx, req.Attestation)
	if err != nil {
		writeError(w, http.StatusForbidden, "attestation_failed", err.Error())
		return
	}
	if !attestationOK {
		risk += 10
	}

	// Argon2id before the transaction, as in Register: holding a pool
	// connection through 64 MiB of hashing wastes the pool.
	salt := randomBytes(16)
	hash, err := s.hashSecret(ctx, secret, salt)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "busy", "server is busy, try again")
		return
	}

	code, err := identity.GenerateOTP()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not generate code")
		return
	}
	intentID := newULID()
	disabled := existingEmail || addressBlocked
	otpHash := identity.HashOTP(s.otpPepper, intentID, code)
	if disabled {
		// No code can match. The hash is still a real HMAC so the row looks
		// like any other to anyone reading the table.
		otpHash = identity.HashOTP(s.otpPepper, intentID, "000000")
	}

	if _, err := s.pool.Exec(ctx, `
		INSERT INTO registration_intents (
			id, email, email_normalized, username, display_name, account_public_key,
			recovery_hash, recovery_salt, recovery_scheme,
			escrow_version, escrow_kdf, escrow_kdf_salt, escrow_cipher,
			escrow_nonce, escrow_ciphertext, escrow_fingerprint,
			otp_hash, expires_at, otp_disabled, ip, subnet, device_id, platform,
			user_agent, risk_score, attestation_kind, attestation_ok)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,
		        now() + $18::interval, $19,$20,$21,$22,$23,$24,$25,$26,$27)`,
		intentID, addr.Display, addr.Normalized, username, strings.TrimSpace(req.DisplayName), pub,
		hash, salt, recoverySchemeHKDF,
		escrow.Version, escrow.KDF, escrow.KDFSalt, escrow.Cipher,
		escrow.Nonce, escrow.Ciphertext, escrow.Fingerprint,
		otpHash, registrationTTL.String(), disabled, ip, net, req.Device.DeviceID, platform,
		truncate(r.UserAgent(), 256), risk, attestationKind, attestationOK); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not start registration")
		return
	}

	var msg email.Message
	switch {
	case existingEmail:
		msg = email.ExistingAccount(addr.Display)
	case addressBlocked:
		msg = email.AddressUnavailable(addr.Display)
	default:
		msg = email.OTP(addr.Display, code, registrationTTL)
	}
	if err := s.sendMail(ctx, msg); err != nil {
		writeError(w, http.StatusBadGateway, "email_delivery_failed",
			"the code could not be delivered, try again")
		return
	}

	s.sessions.Event(ctx, "", "", "registration_started", "info")
	writeJSON(w, http.StatusAccepted, registrationStartResponse{
		IntentID:    intentID,
		EmailMasked: identity.Mask(addr.Display),
		ExpiresIn:   int(registrationTTL.Seconds()),
		ResendAfter: int(registrationResendDelay.Seconds()),
		Delivery:    "sent",
	})
}

// ResendRegistration issues a new code for the same intent. The old code stops
// working, which is why the cooldown and the per-intent send cap exist.
func (s *Server) ResendRegistration(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	ctx := r.Context()
	var emailDisplay, normalized string
	var lastSent time.Time
	var sends int
	var consumed *time.Time
	var disabled bool
	err := s.pool.QueryRow(ctx, `
		SELECT email, email_normalized, last_sent_at, send_count, consumed_at, otp_disabled
		FROM registration_intents WHERE id = $1`, id).
		Scan(&emailDisplay, &normalized, &lastSent, &sends, &consumed, &disabled)
	if err == pgx.ErrNoRows {
		writeError(w, http.StatusNotFound, "invalid_intent", "registration not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if consumed != nil {
		writeError(w, http.StatusGone, "already_used", "this registration is already complete")
		return
	}
	// An expired intent can be re-armed: the person is still the same person,
	// the mailbox is still theirs, and the alternative — "start over and pick
	// a username again" — punishes someone who simply took a coffee break.
	// The cooldown, the per-intent cap and the hourly limits still apply.
	if sends >= registrationMaxSends {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts", "too many codes for this registration")
		return
	}
	if wait := time.Until(lastSent.Add(registrationResendDelay)); wait > 0 {
		w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
		writeError(w, http.StatusTooManyRequests, "too_many_attempts", "wait before requesting another code")
		return
	}
	ip := abuse.ParseIP(clientIP(r))
	dec, err := s.abuse.Consume(ctx, abuse.Email(normalized), ruleResendEmailHour)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		writeLimit(w, dec, "too many codes sent to this address")
		return
	}
	dec, err = s.abuse.Consume(ctx, abuse.IP(ip), ruleResendIPHour)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		writeLimit(w, dec, "too many code requests from this network")
		return
	}

	code, err := identity.GenerateOTP()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not generate code")
		return
	}
	hash := identity.HashOTP(s.otpPepper, id, code)
	if disabled {
		hash = identity.HashOTP(s.otpPepper, id, "000000")
	}
	if _, err := s.pool.Exec(ctx, `
		UPDATE registration_intents
		SET otp_hash = $2, otp_attempts = 0, send_count = send_count + 1,
		    last_sent_at = now(), expires_at = now() + $3::interval
		WHERE id = $1 AND consumed_at IS NULL`, id, hash, registrationTTL.String()); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	var msg email.Message
	if disabled {
		msg = email.ExistingAccount(emailDisplay)
	} else {
		// "Send again" must read as a second letter, not as the first one
		// arriving twice. ResentOTP says the previous code is dead, which is
		// the one fact the person needs after asking for another.
		msg = email.ResentOTP(emailDisplay, code, registrationTTL)
	}
	if err := s.sendMail(ctx, msg); err != nil {
		writeError(w, http.StatusBadGateway, "email_delivery_failed", "the code could not be delivered")
		return
	}
	writeJSON(w, http.StatusAccepted, registrationStartResponse{
		IntentID:    id,
		EmailMasked: identity.Mask(emailDisplay),
		ExpiresIn:   int(registrationTTL.Seconds()),
		ResendAfter: int(registrationResendDelay.Seconds()),
		Delivery:    "sent",
	})
}

type registrationVerifyRequest struct {
	Code string `json:"code"`
}

type registrationVerifyResponse struct {
	UserID      string `json:"user_id"`
	Username    string `json:"username"`
	EmailMasked string `json:"email_masked"`
}

// VerifyRegistration burns the code and creates the account in one
// transaction. The unique index on users.email_normalized is the final
// arbiter: two intents for the same mailbox can both hold a valid code, and
// exactly one insert wins.
func (s *Server) VerifyRegistration(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var req registrationVerifyRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !identity.ValidOTPShape(req.Code) {
		writeError(w, http.StatusBadRequest, "invalid_code", "code must be six digits")
		return
	}
	ctx := r.Context()
	ip := abuse.ParseIP(clientIP(r))
	if dec, err := s.abuse.Consume(ctx, abuse.IP(ip), ruleVerifyIPHour); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many code attempts from this network")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var in registrationIntent
	err = tx.QueryRow(ctx, `
		SELECT id, email, email_normalized, username, display_name, account_public_key,
		       recovery_hash, recovery_salt, recovery_scheme,
		       escrow_version, escrow_kdf, escrow_kdf_salt, escrow_cipher,
		       escrow_nonce, escrow_ciphertext, escrow_fingerprint,
		       otp_hash, otp_attempts, expires_at, consumed_at, otp_disabled, risk_score,
		       attestation_ok
		FROM registration_intents WHERE id = $1 FOR UPDATE`, id).
		Scan(&in.ID, &in.Email, &in.EmailNormalized, &in.Username, &in.DisplayName, &in.AccountPub,
			&in.RecoveryHash, &in.RecoverySalt, &in.RecoveryScheme,
			&in.Escrow.Version, &in.Escrow.KDF, &in.Escrow.KDFSalt, &in.Escrow.Cipher,
			&in.Escrow.Nonce, &in.Escrow.Ciphertext, &in.Escrow.Fingerprint,
			&in.OTPHash, &in.Attempts, &in.Expires, &in.Consumed, &in.OTPDisabled, &in.Risk,
			&in.AttestationOK)
	if err == pgx.ErrNoRows {
		writeError(w, http.StatusNotFound, "invalid_intent", "registration not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if in.Consumed != nil {
		writeError(w, http.StatusGone, "already_used", "this registration is already complete")
		return
	}
	if time.Now().After(in.Expires) {
		writeError(w, http.StatusGone, "code_expired", "the code has expired, request a new one")
		return
	}
	if in.Attempts >= registrationMaxAttempts {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts", "too many wrong codes")
		return
	}

	if in.OTPDisabled || !identity.VerifyOTP(s.otpPepper, id, req.Code, in.OTPHash) {
		if _, err := tx.Exec(ctx, `
			UPDATE registration_intents SET otp_attempts = otp_attempts + 1 WHERE id = $1`, id); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if err := tx.Commit(ctx); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "commit")
			return
		}
		s.sessions.Event(ctx, "", "", "otp_failed", "warning")
		writeError(w, http.StatusUnauthorized, "invalid_code", "the code is not correct")
		return
	}

	var taken bool
	if err := tx.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM users WHERE lower(username) = $1)`,
		in.Username).Scan(&taken); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if taken {
		writeError(w, http.StatusConflict, "username_taken", "username is already taken")
		return
	}
	if err := tx.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM users WHERE email_normalized = $1)`,
		in.EmailNormalized).Scan(&taken); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if taken {
		// The person proved control of the mailbox, so telling them an account
		// already exists reveals nothing they cannot discover by signing in.
		writeError(w, http.StatusConflict, "email_taken", "this email already has an account")
		return
	}

	userID := newULID()
	if _, err := tx.Exec(ctx, `
		INSERT INTO users (id, username, display_name, email, email_normalized,
		                   email_verified_at, email_added_at, recovery_hash, recovery_salt,
		                   recovery_scheme, status)
		VALUES ($1, $2, $3, $4, $5, now(), now(), $6, $7, $8, 'active')`,
		userID, in.Username, in.DisplayName, in.Email, in.EmailNormalized,
		in.RecoveryHash, in.RecoverySalt, in.RecoveryScheme); err != nil {
		if constraint := uniqueConstraint(err); constraint != "" {
			switch constraint {
			case "users_email_normalized_idx", "users_email_lower_idx":
				writeError(w, http.StatusConflict, "email_taken", "this email already has an account")
			case "users_username_lower_idx":
				writeError(w, http.StatusConflict, "username_taken", "username is already taken")
			default:
				writeError(w, http.StatusConflict, "conflict", "account could not be created")
			}
			return
		}
		slog.Error("create account failed", "err", err.Error())
		writeError(w, http.StatusInternalServerError, "internal", "could not create account")
		return
	}
	if _, err := ensureSavedTx(ctx, tx, userID); err != nil {
		writeError(w, 500, "internal", "could not create saved messages")
		return
	}
	if _, err := tx.Exec(ctx, `INSERT INTO account_keys (account_id, public_key) VALUES ($1, $2)`,
		userID, in.AccountPub); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not store account key")
		return
	}
	if err := saveEscrow(ctx, tx, userID, in.Escrow); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not store recovery escrow")
		return
	}
	if err := s.trust.Initialize(ctx, tx, userID, map[string]any{
		"disposable":  identity.IsDisposable(identity.Domain(in.Email)),
		"attestation": in.AttestationOK,
	}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not initialise trust")
		return
	}
	// The chat with NEXUS is part of the account, not an afterthought: it is
	// created in the same transaction as the account and the welcome card.
	if _, err := s.emitSystemEventTx(ctx, tx, userID, welcomeEvent(in.Username, in.Email)); err != nil {
		slog.Error("welcome event failed", "err", err.Error())
		writeError(w, http.StatusInternalServerError, "internal", "could not create the account")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE registration_intents SET consumed_at = now(), user_id = $2
		WHERE id = $1 AND consumed_at IS NULL`, id, userID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}

	// Other pending intents for this mailbox are now pointless. This runs after
	// the commit on purpose: updating the row another transaction holds while
	// that transaction waits on the unique index is a deadlock, not a race
	// worth winning.
	_, _ = s.pool.Exec(ctx, `
		UPDATE registration_intents SET consumed_at = now()
		WHERE email_normalized = $1 AND consumed_at IS NULL AND id <> $2`,
		in.EmailNormalized, id)

	s.sessions.Event(ctx, userID, "", "account_created", "info")
	s.queueMail(email.Welcome(in.Email, in.Username, time.Now()))
	writeJSON(w, http.StatusCreated, registrationVerifyResponse{
		UserID:      userID,
		Username:    in.Username,
		EmailMasked: identity.Mask(in.Email),
	})
}

// RegistrationStatus lets the app resume after being closed. It never returns
// the code or the address, only whether the intent is still usable.
func (s *Server) RegistrationStatus(w http.ResponseWriter, r *http.Request) {
	var emailDisplay string
	var expires time.Time
	var consumed *time.Time
	err := s.pool.QueryRow(r.Context(), `
		SELECT email, expires_at, consumed_at FROM registration_intents WHERE id = $1`,
		r.PathValue("id")).Scan(&emailDisplay, &expires, &consumed)
	if err == pgx.ErrNoRows {
		writeError(w, http.StatusNotFound, "invalid_intent", "registration not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	status := "pending"
	switch {
	case consumed != nil:
		status = "consumed"
	case time.Now().After(expires):
		status = "expired"
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"status":       status,
		"email_masked": identity.Mask(emailDisplay),
		"expires_in":   maxInt(0, int(time.Until(expires).Seconds())),
	})
}

// --- email change ----------------------------------------------------------

type emailChangeStartRequest struct {
	Email string `json:"email"`
}

type emailChangeResponse struct {
	ChangeID    string `json:"change_id"`
	EmailMasked string `json:"email_masked"`
	ExpiresIn   int    `json:"expires_in"`
	ResendAfter int    `json:"resend_after"`
	Delivery    string `json:"delivery"`
}

// StartEmailChange sends a code to the new mailbox and a warning to the old
// one. The warning is the part that makes a silent takeover loud.
func (s *Server) StartEmailChange(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if !s.mailStatus.Configured {
		writeError(w, http.StatusServiceUnavailable, "email_unavailable",
			"email delivery is not configured on this server")
		return
	}
	var req emailChangeStartRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	addr, err := identity.Parse(req.Email)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_email", err.Error())
		return
	}
	ctx := r.Context()
	dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID), ruleChangeHour, ruleChangeDay)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if !dec.Allowed {
		writeLimit(w, dec, "too many email changes")
		return
	}

	var current string
	if err := s.pool.QueryRow(ctx, `
		SELECT coalesce(email, '') FROM users WHERE id = $1`, c.UserID).Scan(&current); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if currentAddr, err := identity.Parse(current); err == nil && currentAddr.Normalized == addr.Normalized {
		writeError(w, http.StatusBadRequest, "email_unchanged", "this is already your email")
		return
	}
	var taken bool
	if err := s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM users WHERE email_normalized = $1 AND id <> $2)`,
		addr.Normalized, c.UserID).Scan(&taken); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	changeID := newULID()
	code, err := identity.GenerateOTP()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not generate code")
		return
	}
	hash := identity.HashOTP(s.otpPepper, changeID, code)
	if taken {
		hash = identity.HashOTP(s.otpPepper, changeID, "000000")
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, `
		UPDATE email_changes SET consumed_at = now()
		WHERE user_id = $1 AND consumed_at IS NULL`, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO email_changes (id, user_id, new_email, new_email_normalized,
		                           otp_hash, expires_at, otp_disabled)
		VALUES ($1, $2, $3, $4, $5, now() + $6::interval, $7)`,
		changeID, c.UserID, addr.Display, addr.Normalized, hash,
		emailChangeTTL.String(), taken); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}

	var msg email.Message
	if taken {
		msg = email.ExistingAccount(addr.Display)
	} else {
		msg = email.OTP(addr.Display, code, emailChangeTTL)
	}
	if err := s.sendMail(ctx, msg); err != nil {
		writeError(w, http.StatusBadGateway, "email_delivery_failed", "the code could not be delivered")
		return
	}
	if current != "" {
		// Best effort: a warning to the old mailbox must not fail the change.
		_ = s.sendMail(ctx, email.EmailChangeRequested(current, identity.Mask(addr.Display)))
	}
	s.sessions.Event(ctx, c.UserID, c.DeviceID, "email_change_started", "warning")
	_ = s.EmitSystemEvent(ctx, c.UserID, SystemEvent{
		Kind:   EventEmailChange,
		Title:  "Запрошена смена почты",
		Body:   "Код подтверждения отправлен на " + identity.Mask(addr.Display) + ". Адрес изменится только после ввода кода.",
		Action: &SystemAction{Type: "email", Label: "Открыть настройки почты"},
		Dedupe: "email-change:" + changeID,
	})
	writeJSON(w, http.StatusAccepted, emailChangeResponse{
		ChangeID:    changeID,
		EmailMasked: identity.Mask(addr.Display),
		ExpiresIn:   int(emailChangeTTL.Seconds()),
		ResendAfter: int(emailChangeResendDelay.Seconds()),
		Delivery:    "sent",
	})
}

type emailChangeConfirmRequest struct {
	ChangeID string `json:"change_id"`
	Code     string `json:"code"`
}

// ConfirmEmailChange swaps the address atomically and records the old one in
// email_history, so a suspended account cannot shed an address and reappear.
func (s *Server) ConfirmEmailChange(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req emailChangeConfirmRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !identity.ValidOTPShape(req.Code) {
		writeError(w, http.StatusBadRequest, "invalid_code", "code must be six digits")
		return
	}
	ctx := r.Context()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var change struct {
		NewEmail      string
		NewNormalized string
		Hash          []byte
		Attempts      int
		Expires       time.Time
		Consumed      *time.Time
		Disabled      bool
	}
	err = tx.QueryRow(ctx, `
		SELECT new_email, new_email_normalized, otp_hash, otp_attempts, expires_at, consumed_at, otp_disabled
		FROM email_changes WHERE id = $1 AND user_id = $2 FOR UPDATE`, req.ChangeID, c.UserID).
		Scan(&change.NewEmail, &change.NewNormalized, &change.Hash, &change.Attempts,
			&change.Expires, &change.Consumed, &change.Disabled)
	if err == pgx.ErrNoRows {
		writeError(w, http.StatusNotFound, "invalid_intent", "email change not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if change.Consumed != nil {
		writeError(w, http.StatusGone, "already_used", "this change is already complete")
		return
	}
	if time.Now().After(change.Expires) {
		writeError(w, http.StatusGone, "code_expired", "the code has expired")
		return
	}
	if change.Attempts >= registrationMaxAttempts {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts", "too many wrong codes")
		return
	}
	if change.Disabled || !identity.VerifyOTP(s.otpPepper, req.ChangeID, req.Code, change.Hash) {
		if _, err := tx.Exec(ctx, `UPDATE email_changes SET otp_attempts = otp_attempts + 1 WHERE id = $1`,
			req.ChangeID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if err := tx.Commit(ctx); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "commit")
			return
		}
		writeError(w, http.StatusUnauthorized, "invalid_code", "the code is not correct")
		return
	}

	var oldEmail string
	var oldVerified *time.Time
	if err := tx.QueryRow(ctx, `
		SELECT coalesce(email, ''), email_verified_at FROM users WHERE id = $1 FOR UPDATE`,
		c.UserID).Scan(&oldEmail, &oldVerified); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var taken bool
	if err := tx.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM users WHERE email_normalized = $1 AND id <> $2)`,
		change.NewNormalized, c.UserID).Scan(&taken); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if taken {
		writeError(w, http.StatusConflict, "email_taken", "this email already has an account")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE users SET email = $1, email_normalized = $2, email_verified_at = now(),
		                 email_added_at = now(), updated_at = now()
		WHERE id = $3`, change.NewEmail, change.NewNormalized, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if oldEmail != "" {
		if _, err := tx.Exec(ctx, `
			INSERT INTO email_history (user_id, email, email_normalized, released_at, reason)
			VALUES ($1, $2, $3, now(), 'changed')`,
			c.UserID, oldEmail, strings.ToLower(oldEmail)); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}
	if _, err := tx.Exec(ctx, `
		UPDATE email_changes SET consumed_at = now() WHERE id = $1`, req.ChangeID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "commit")
		return
	}

	if oldEmail != "" {
		_ = s.sendMail(ctx, email.EmailChangedNotice(oldEmail, identity.Mask(change.NewEmail)))
	}
	_ = s.sendMail(ctx, email.EmailChangedConfirmed(change.NewEmail))
	s.sessions.Event(ctx, c.UserID, c.DeviceID, "email_changed", "warning")
	_ = s.EmitSystemEvent(ctx, c.UserID, SystemEvent{
		Kind:   EventEmailChanged,
		Title:  "Почта аккаунта изменена",
		Body:   "Новый адрес " + identity.Mask(change.NewEmail) + " подтверждён и привязан к аккаунту.",
		Fields: []SystemField{{Label: "Новый адрес", Value: identity.Mask(change.NewEmail)}},
		Action: &SystemAction{Type: "email", Label: "Открыть настройки почты"},
		Dedupe: "email-changed:" + req.ChangeID,
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"email":        change.NewEmail,
		"email_masked": identity.Mask(change.NewEmail),
		"verified_at":  time.Now().UTC().Format(time.RFC3339),
	})
}

// ResendEmailChange is the same cooldown and cap as registration, applied to
// the change row.
func (s *Server) ResendEmailChange(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		ChangeID string `json:"change_id"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ctx := r.Context()
	var newEmail, normalized string
	var lastSent time.Time
	var sends int
	var expires time.Time
	var consumed *time.Time
	var disabled bool
	err := s.pool.QueryRow(ctx, `
		SELECT new_email, new_email_normalized, last_sent_at, send_count, expires_at, consumed_at, otp_disabled
		FROM email_changes WHERE id = $1 AND user_id = $2`, req.ChangeID, c.UserID).
		Scan(&newEmail, &normalized, &lastSent, &sends, &expires, &consumed, &disabled)
	if err == pgx.ErrNoRows {
		writeError(w, http.StatusNotFound, "invalid_intent", "email change not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if consumed != nil || time.Now().After(expires) {
		writeError(w, http.StatusGone, "code_expired", "this change has expired")
		return
	}
	if sends >= emailChangeMaxSends {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts", "too many codes")
		return
	}
	if wait := time.Until(lastSent.Add(emailChangeResendDelay)); wait > 0 {
		w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
		writeError(w, http.StatusTooManyRequests, "too_many_attempts", "wait before requesting another code")
		return
	}
	code, err := identity.GenerateOTP()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not generate code")
		return
	}
	hash := identity.HashOTP(s.otpPepper, req.ChangeID, code)
	if disabled {
		hash = identity.HashOTP(s.otpPepper, req.ChangeID, "000000")
	}
	if _, err := s.pool.Exec(ctx, `
		UPDATE email_changes SET otp_hash = $2, otp_attempts = 0, send_count = send_count + 1,
		       last_sent_at = now(), expires_at = now() + $3::interval
		WHERE id = $1 AND user_id = $4`,
		req.ChangeID, hash, emailChangeTTL.String(), c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var msg email.Message
	if disabled {
		msg = email.ExistingAccount(newEmail)
	} else {
		msg = email.ResentOTP(newEmail, code, emailChangeTTL)
	}
	if err := s.sendMail(ctx, msg); err != nil {
		writeError(w, http.StatusBadGateway, "email_delivery_failed", "the code could not be delivered")
		return
	}
	_ = normalized
	writeJSON(w, http.StatusAccepted, emailChangeResponse{
		ChangeID:    req.ChangeID,
		EmailMasked: identity.Mask(newEmail),
		ExpiresIn:   int(emailChangeTTL.Seconds()),
		ResendAfter: int(emailChangeResendDelay.Seconds()),
		Delivery:    "sent",
	})
}

// GetEmail is the owner's view: the full address, whether it is verified, and
// any pending change. Other users never see this.
func (s *Server) GetEmail(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	var emailDisplay string
	var verified *time.Time
	if err := s.pool.QueryRow(ctx, `
		SELECT coalesce(email, ''), email_verified_at FROM users WHERE id = $1`, c.UserID).
		Scan(&emailDisplay, &verified); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	out := map[string]any{
		"email":        emailDisplay,
		"email_masked": identity.Mask(emailDisplay),
		"verified":     verified != nil,
	}
	if verified != nil {
		out["verified_at"] = verified.UTC().Format(time.RFC3339)
	}
	var changeID, newEmail string
	var expires time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT id, new_email, expires_at FROM email_changes
		WHERE user_id = $1 AND consumed_at IS NULL AND expires_at > now()
		ORDER BY created_at DESC LIMIT 1`, c.UserID).Scan(&changeID, &newEmail, &expires)
	if err == nil {
		out["pending_change"] = map[string]any{
			"change_id":    changeID,
			"email_masked": identity.Mask(newEmail),
			"expires_in":   maxInt(0, int(time.Until(expires).Seconds())),
		}
	}
	writeJSON(w, http.StatusOK, out)
}

// --- attestation -----------------------------------------------------------

type attestationChallengeRequest struct {
	Platform string `json:"platform"`
}

// AttestationChallenge issues a one-use nonce for App Attest. Play Integrity
// does not need one but uses the same endpoint so the client has one flow.
func (s *Server) AttestationChallenge(w http.ResponseWriter, r *http.Request) {
	var req attestationChallengeRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Platform != "ios" && req.Platform != "android" {
		writeError(w, http.StatusBadRequest, "invalid_request", "platform must be ios or android")
		return
	}
	ctx := r.Context()
	ip := abuse.ParseIP(clientIP(r))
	if dec, err := s.abuse.Consume(ctx, abuse.IP(ip), ruleChallengeIPHour); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many attestation challenges")
		return
	}
	raw := randomBytes(32)
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO attestation_challenges (id, challenge, platform, expires_at)
		VALUES ($1, $2, $3, now() + $4::interval)`,
		newULID(), raw, req.Platform, attestationChallengeTTL.String()); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"challenge":  attestation.EncodeChallenge(raw),
		"expires_in": int(attestationChallengeTTL.Seconds()),
	})
}

// verifyAttestation consumes the challenge and checks the statement. A present
// statement that fails is an error; an absent one is a risk point, because
// App Attest is not available on every device and refusing those people would
// be worse than the abuse it prevents.
func (s *Server) verifyAttestation(ctx context.Context, p *attestationPayload) (string, bool, error) {
	if p == nil || strings.TrimSpace(p.Token) == "" {
		return "", false, nil
	}
	platform := p.Platform
	if platform != "ios" && platform != "android" {
		return "", false, errors.New("attestation platform must be ios or android")
	}
	if p.Challenge != "" {
		raw, err := decodeB64(p.Challenge)
		if err != nil {
			return "", false, errors.New("attestation challenge is not base64")
		}
		tag, err := s.pool.Exec(ctx, `
			UPDATE attestation_challenges SET used_at = now()
			WHERE challenge = $1 AND platform = $2 AND used_at IS NULL AND expires_at > now()`,
			raw, platform)
		if err != nil {
			return "", false, errors.New("attestation challenge could not be checked")
		}
		if tag.RowsAffected() == 0 {
			return "", false, errors.New("attestation challenge is expired or already used")
		}
	}
	res, err := s.attestation.Verify(ctx, attestation.Request{
		Platform: platform, Token: p.Token, KeyID: p.KeyID, Challenge: p.Challenge,
	})
	if err != nil {
		slog.Warn("attestation failed", "platform", platform, "err", err.Error())
		return platform, false, errors.New("attestation could not be verified")
	}
	if !res.Verified {
		if res.Reason == "not_configured" {
			return platform, false, nil
		}
		return platform, false, errors.New("attestation was rejected")
	}
	return platform, true, nil
}

// --- helpers ---------------------------------------------------------------

type registrationIntent struct {
	ID              string
	Email           string
	EmailNormalized string
	Username        string
	DisplayName     string
	AccountPub      []byte
	RecoveryHash    []byte
	RecoverySalt    []byte
	RecoveryScheme  string
	Escrow          escrowRecord
	OTPHash         []byte
	Attempts        int
	Expires         time.Time
	Consumed        *time.Time
	OTPDisabled     bool
	Risk            int
	AttestationOK   bool
}

func (s *Server) sendMail(ctx context.Context, msg email.Message) error {
	addr, parseErr := identity.Parse(msg.To)
	if parseErr == nil {
		var suppressed bool
		if err := s.pool.QueryRow(ctx, `
			SELECT EXISTS (SELECT 1 FROM email_suppressions WHERE email_normalized = $1)`,
			addr.Normalized).Scan(&suppressed); err == nil && suppressed {
			return email.ErrSuppressed
		}
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	err := s.mail.Send(ctx, msg)
	if err == nil {
		return nil
	}
	if errors.Is(err, email.ErrNotConfigured) {
		return err
	}
	var de *email.DeliveryError
	// Only a rejected recipient justifies suppressing the address. A 5xx at
	// auth or at MAIL FROM is our own misconfiguration, and remembering it
	// would lock real people out until someone deletes a row by hand.
	if errors.As(err, &de) && de.Permanent && de.Phase == "rcpt" {
		// A hard bounce is worth remembering: retrying a dead mailbox only
		// burns sender reputation.
		normalized := strings.ToLower(msg.To)
		if parsed, parseErr := identity.Parse(msg.To); parseErr == nil {
			normalized = parsed.Normalized
		}
		_, _ = s.pool.Exec(context.WithoutCancel(ctx), `
			INSERT INTO email_suppressions (email_normalized, reason)
			VALUES ($1, $2) ON CONFLICT (email_normalized) DO NOTHING`,
			normalized, de.Code)
	}
	slog.Warn("email delivery failed", "kind", msg.Kind, "code", deliveryCode(err))
	return err
}

func deliveryCode(err error) string {
	var de *email.DeliveryError
	if errors.As(err, &de) {
		return de.Code
	}
	return "unknown"
}

func writeLimit(w http.ResponseWriter, d abuse.Decision, detail string) {
	wait := int(d.RetryAfter(time.Now()).Seconds())
	if wait < 1 {
		wait = 1
	}
	w.Header().Set("Retry-After", strconv.Itoa(wait))
	writeError(w, http.StatusTooManyRequests, "too_many_attempts", detail)
}

func uniqueConstraint(err error) string {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) && pgErr.Code == "23505" {
		return pgErr.ConstraintName
	}
	return ""
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n]
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
