-- +goose Up
-- Stage 4 MVP schema: passkeys, account/device trust, key packages,
-- contacts, read state, uploads, attachments, push tokens, WS tickets.

ALTER TABLE users ADD COLUMN IF NOT EXISTS email text;
CREATE UNIQUE INDEX IF NOT EXISTS users_email_lower_idx
    ON users (lower(email)) WHERE email IS NOT NULL;

ALTER TABLE sessions
    ADD COLUMN IF NOT EXISTS access_hash bytea,
    ADD COLUMN IF NOT EXISTS access_expires timestamptz;
CREATE UNIQUE INDEX IF NOT EXISTS sessions_access_hash_idx
    ON sessions (access_hash) WHERE access_hash IS NOT NULL;

CREATE TABLE IF NOT EXISTS passkey_credentials (
    id            text PRIMARY KEY,
    user_id       text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    credential_id bytea NOT NULL UNIQUE,
    public_key    bytea NOT NULL,
    sign_count    bigint NOT NULL DEFAULT 0,
    transports    text,
    aaguid        bytea,
    name          text NOT NULL DEFAULT 'Passkey',
    created_at    timestamptz NOT NULL DEFAULT now(),
    last_used_at  timestamptz
);
CREATE INDEX IF NOT EXISTS passkey_credentials_user_idx ON passkey_credentials (user_id);

CREATE TABLE IF NOT EXISTS webauthn_sessions (
    id         text PRIMARY KEY,
    user_id    text,                -- NULL for login discovery
    kind       text NOT NULL CHECK (kind IN ('register', 'login')),
    data       jsonb NOT NULL,
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS account_keys (
    account_id text PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    public_key bytea NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS device_certificates (
    device_id   text PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
    account_id  text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    public_key  bytea NOT NULL UNIQUE,
    certificate bytea NOT NULL,
    issued_at   timestamptz NOT NULL,
    revoked_at  timestamptz,
    revocation  bytea
);
CREATE INDEX IF NOT EXISTS device_certificates_account_idx
    ON device_certificates (account_id) WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS device_key_packages (
    id           text PRIMARY KEY,
    device_id    text NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    key_package  bytea NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    expires_at   timestamptz NOT NULL,
    consumed_at  timestamptz
);
CREATE INDEX IF NOT EXISTS device_key_packages_available_idx
    ON device_key_packages (device_id, expires_at)
    WHERE consumed_at IS NULL;

CREATE TABLE IF NOT EXISTS contacts (
    owner_id   text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    alias      text,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (owner_id, user_id)
);

CREATE TABLE IF NOT EXISTS blocks (
    owner_id   text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (owner_id, user_id)
);

CREATE TABLE IF NOT EXISTS read_state (
    user_id          text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    chat_id          text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    last_read_seq    bigint NOT NULL DEFAULT 0,
    last_read_msg_id text,
    updated_at       timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, chat_id)
);

CREATE TABLE IF NOT EXISTS uploads (
    id              text PRIMARY KEY,
    owner_id        text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id       text NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    size            bigint NOT NULL,
    chunk_size      integer NOT NULL,
    total_chunks    integer NOT NULL,
    received_chunks integer[] NOT NULL DEFAULT '{}',
    sha256          bytea NOT NULL,
    mime            text NOT NULL,
    kind            text NOT NULL,
    status          text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'complete', 'aborted')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    completed_at    timestamptz
);

CREATE TABLE IF NOT EXISTS attachments (
    id          text PRIMARY KEY,
    upload_id   text NOT NULL REFERENCES uploads(id),
    owner_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    size        bigint NOT NULL,
    sha256      bytea NOT NULL,
    mime        text NOT NULL,
    kind        text NOT NULL,
    storage_key text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS attachments_owner_idx ON attachments (owner_id, created_at DESC);

CREATE TABLE IF NOT EXISTS push_tokens (
    device_id  text PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
    provider   text NOT NULL CHECK (provider IN ('apns', 'fcm')),
    token      text NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS ws_tickets (
    ticket_hash bytea PRIMARY KEY,
    session_id  text NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    user_id     text NOT NULL,
    device_id   text NOT NULL,
    expires_at  timestamptz NOT NULL,
    used_at     timestamptz
);

CREATE TABLE IF NOT EXISTS security_events (
    id         bigserial PRIMARY KEY,
    user_id    text,
    device_id  text,
    kind       text NOT NULL,
    severity   text NOT NULL,
    metadata   jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS security_events_user_idx ON security_events (user_id, created_at DESC);

-- +goose Down
DROP TABLE IF EXISTS security_events;
DROP TABLE IF EXISTS ws_tickets;
DROP TABLE IF EXISTS push_tokens;
DROP TABLE IF EXISTS attachments;
DROP TABLE IF EXISTS uploads;
DROP TABLE IF EXISTS read_state;
DROP TABLE IF EXISTS blocks;
DROP TABLE IF EXISTS contacts;
DROP TABLE IF EXISTS device_key_packages;
DROP TABLE IF EXISTS device_certificates;
DROP TABLE IF EXISTS account_keys;
DROP TABLE IF EXISTS webauthn_sessions;
DROP TABLE IF EXISTS passkey_credentials;
DROP INDEX IF EXISTS sessions_access_hash_idx;
ALTER TABLE sessions DROP COLUMN IF EXISTS access_expires, DROP COLUMN IF EXISTS access_hash;
DROP INDEX IF EXISTS users_email_lower_idx;
ALTER TABLE users DROP COLUMN IF EXISTS email;
