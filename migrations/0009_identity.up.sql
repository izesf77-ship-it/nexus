-- +goose Up
-- Stage 6: email identity.
--
-- Email becomes the thing a new account is built on, but it never becomes a
-- public identifier: `username` stays the only name other people see. The
-- address is stored twice — `email` is what the person typed (and what mail is
-- delivered to), `email_normalized` is the provider-aware uniqueness key.
--
-- Existing accounts keep working: their email stays NULL, `email_verified_at`
-- stays NULL, and nothing about login, device certificates or MLS changes.

ALTER TABLE users
    ADD COLUMN IF NOT EXISTS email_normalized text,
    ADD COLUMN IF NOT EXISTS email_verified_at timestamptz,
    ADD COLUMN IF NOT EXISTS email_added_at timestamptz;

-- 0006 stored `email` but nothing wrote to it. Normalise whatever is there so
-- the new unique index cannot fail on case differences.
UPDATE users SET email = lower(trim(email)) WHERE email IS NOT NULL AND email <> lower(trim(email));
UPDATE users SET email_normalized = email
WHERE email IS NOT NULL AND email_normalized IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS users_email_normalized_idx
    ON users (email_normalized) WHERE email_normalized IS NOT NULL;

-- One row per "prove this mailbox, then create the account". The account is
-- not created until the code is verified, so a half-finished registration
-- cannot hold a username or an email address.
CREATE TABLE IF NOT EXISTS registration_intents (
    id                  text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    email               text NOT NULL,
    email_normalized    text NOT NULL,
    username            text NOT NULL,
    display_name        text NOT NULL,
    account_public_key  bytea NOT NULL,
    recovery_hash       bytea NOT NULL,
    recovery_salt       bytea NOT NULL,
    recovery_scheme     text NOT NULL DEFAULT 'hkdf-v1',
    escrow_version      integer NOT NULL,
    escrow_kdf          text NOT NULL,
    escrow_kdf_salt     bytea NOT NULL,
    escrow_cipher       text NOT NULL,
    escrow_nonce        bytea NOT NULL,
    escrow_ciphertext   bytea NOT NULL,
    escrow_fingerprint  bytea NOT NULL,
    otp_hash            bytea NOT NULL,
    otp_attempts        integer NOT NULL DEFAULT 0,
    send_count          integer NOT NULL DEFAULT 1,
    last_sent_at        timestamptz NOT NULL DEFAULT now(),
    expires_at          timestamptz NOT NULL,
    consumed_at         timestamptz,
    user_id             text REFERENCES users(id) ON DELETE SET NULL,
    -- When the address already belongs to an account we still create an intent
    -- and still answer 202, but the mail says "you already have an account"
    -- and no code can match. That keeps the endpoint from being an oracle.
    otp_disabled        boolean NOT NULL DEFAULT false,
    ip                  text,
    subnet              text,
    device_id           text,
    platform            text,
    user_agent          text,
    risk_score          integer NOT NULL DEFAULT 0,
    attestation_kind    text,
    attestation_ok      boolean NOT NULL DEFAULT false,
    created_at          timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT registration_intents_attempts_check CHECK (otp_attempts >= 0),
    CONSTRAINT registration_intents_sends_check CHECK (send_count BETWEEN 1 AND 20)
);
CREATE INDEX IF NOT EXISTS registration_intents_email_idx
    ON registration_intents (email_normalized, created_at DESC);
CREATE INDEX IF NOT EXISTS registration_intents_expiry_idx
    ON registration_intents (expires_at) WHERE consumed_at IS NULL;
CREATE INDEX IF NOT EXISTS registration_intents_ip_idx
    ON registration_intents (ip, created_at DESC) WHERE ip IS NOT NULL;

-- Changing the address of an existing account is a separate proof: the code
-- goes to the new mailbox, and the old mailbox gets a notice.
CREATE TABLE IF NOT EXISTS email_changes (
    id                   text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    user_id              text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    new_email            text NOT NULL,
    new_email_normalized text NOT NULL,
    otp_hash             bytea NOT NULL,
    otp_attempts         integer NOT NULL DEFAULT 0,
    send_count           integer NOT NULL DEFAULT 1,
    last_sent_at         timestamptz NOT NULL DEFAULT now(),
    expires_at           timestamptz NOT NULL,
    consumed_at          timestamptz,
    -- The target address already belongs to an account: the letter says so and
    -- no code can match, so the endpoint is not an oracle.
    otp_disabled         boolean NOT NULL DEFAULT false,
    created_at           timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS email_changes_active_idx
    ON email_changes (user_id) WHERE consumed_at IS NULL;

-- Addresses an account used to own. Kept after the change so a suspended
-- account cannot shed its address and reappear as a new registration the same
-- day, and so "this address was released on ..." has an answer.
CREATE TABLE IF NOT EXISTS email_history (
    id               bigserial PRIMARY KEY,
    user_id          text REFERENCES users(id) ON DELETE SET NULL,
    email            text NOT NULL,
    email_normalized text NOT NULL,
    acquired_at      timestamptz NOT NULL DEFAULT now(),
    released_at      timestamptz,
    reason           text NOT NULL DEFAULT 'changed'
);
CREATE INDEX IF NOT EXISTS email_history_normalized_idx
    ON email_history (email_normalized, released_at DESC);

-- Fixed-window counters shared by every replica. Login still has its
-- per-process limiter; everything that guards registration, OTP, messaging and
-- contact growth goes through this table, because a per-process counter with
-- two replicas is half a limit.
CREATE TABLE IF NOT EXISTS usage_counters (
    subject      text NOT NULL,
    bucket       text NOT NULL,
    window_start timestamptz NOT NULL,
    count        integer NOT NULL DEFAULT 0,
    PRIMARY KEY (subject, bucket, window_start)
);
CREATE INDEX IF NOT EXISTS usage_counters_window_idx ON usage_counters (window_start);

-- Hard-bounced addresses. Kept so a broken mailbox is not hammered on every
-- resend; the reason is a provider code, never the message body.
CREATE TABLE IF NOT EXISTS email_suppressions (
    email_normalized text PRIMARY KEY,
    reason           text NOT NULL,
    created_at       timestamptz NOT NULL DEFAULT now()
);

-- +goose Down
DROP TABLE IF EXISTS email_suppressions;
DROP TABLE IF EXISTS usage_counters;
DROP INDEX IF EXISTS email_history_normalized_idx;
DROP TABLE IF EXISTS email_history;
DROP INDEX IF EXISTS email_changes_active_idx;
DROP TABLE IF EXISTS email_changes;
DROP INDEX IF EXISTS registration_intents_ip_idx;
DROP INDEX IF EXISTS registration_intents_expiry_idx;
DROP INDEX IF EXISTS registration_intents_email_idx;
DROP TABLE IF EXISTS registration_intents;
DROP INDEX IF EXISTS users_email_normalized_idx;
ALTER TABLE users
    DROP COLUMN IF EXISTS email_added_at,
    DROP COLUMN IF EXISTS email_verified_at,
    DROP COLUMN IF EXISTS email_normalized;
