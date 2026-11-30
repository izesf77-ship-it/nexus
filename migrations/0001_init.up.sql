-- +goose Up
-- Stage 2 baseline: identity, devices, sessions, chats, messages, delivery.
-- Extended tables (media, support, moderation) are added by later migrations.

CREATE TABLE users (
    id           text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    username     text,
    display_name text NOT NULL CHECK (char_length(display_name) BETWEEN 1 AND 64),
    bio          text CHECK (char_length(bio) <= 512),
    phone_hash   bytea,
    email_hash   bytea,
    status       text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended', 'deleted')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    updated_at   timestamptz NOT NULL DEFAULT now(),
    deleted_at   timestamptz
);
CREATE UNIQUE INDEX users_username_lower_idx ON users (lower(username)) WHERE username IS NOT NULL;
CREATE INDEX users_phone_hash_idx ON users (phone_hash) WHERE phone_hash IS NOT NULL;

CREATE TABLE devices (
    id             text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    user_id        text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    platform       text NOT NULL CHECK (platform IN ('ios', 'android', 'web', 'desktop')),
    name           text NOT NULL,
    app_version    text,
    push_token     text,
    push_provider  text CHECK (push_provider IN ('apns', 'fcm')),
    last_acked_seq bigint NOT NULL DEFAULT 0,
    last_seen_at   timestamptz,
    created_at     timestamptz NOT NULL DEFAULT now(),
    revoked_at     timestamptz
);
CREATE INDEX devices_user_idx ON devices (user_id) WHERE revoked_at IS NULL;

CREATE TABLE sessions (
    id             text PRIMARY KEY,
    user_id        text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    device_id      text NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    created_at     timestamptz NOT NULL DEFAULT now(),
    last_used_at   timestamptz,
    revoked_at     timestamptz,
    revoked_reason text
);

CREATE TABLE refresh_tokens (
    id          text PRIMARY KEY,
    session_id  text NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
    token_hash  bytea NOT NULL UNIQUE,
    expires_at  timestamptz NOT NULL,
    used_at     timestamptz,
    replaced_by text,
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX refresh_tokens_session_idx ON refresh_tokens (session_id);

CREATE TABLE chats (
    id                 text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    type               text NOT NULL CHECK (type IN ('direct', 'group', 'channel', 'support')),
    title              text,
    created_by         text REFERENCES users (id),
    last_seq           bigint NOT NULL DEFAULT 0,
    discussion_chat_id text REFERENCES chats (id),
    encryption         text NOT NULL DEFAULT 'mls' CHECK (encryption IN ('mls', 'none')),
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now(),
    deleted_at         timestamptz
);

CREATE TABLE chat_members (
    chat_id     text NOT NULL REFERENCES chats (id) ON DELETE CASCADE,
    user_id     text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    role        text NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'admin', 'moderator', 'member')),
    permissions bigint NOT NULL DEFAULT 0,
    joined_at   timestamptz NOT NULL DEFAULT now(),
    left_at     timestamptz,
    invited_by  text REFERENCES users (id),
    PRIMARY KEY (chat_id, user_id)
);
CREATE INDEX chat_members_user_idx ON chat_members (user_id) WHERE left_at IS NULL;

CREATE TABLE messages (
    id               text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    chat_id          text NOT NULL REFERENCES chats (id) ON DELETE CASCADE,
    chat_seq         bigint NOT NULL,
    sender_id        text NOT NULL REFERENCES users (id),
    sender_device_id text NOT NULL REFERENCES devices (id),
    client_msg_id    uuid NOT NULL,
    type             text NOT NULL DEFAULT 'text',
    payload          jsonb NOT NULL DEFAULT '{}'::jsonb,
    reply_to         text REFERENCES messages (id),
    thread_root      text REFERENCES messages (id),
    edit_count       integer NOT NULL DEFAULT 0,
    created_at       timestamptz NOT NULL DEFAULT now(),
    edited_at        timestamptz,
    deleted_at       timestamptz,
    UNIQUE (chat_id, chat_seq),
    UNIQUE (sender_device_id, client_msg_id)
);
CREATE INDEX messages_chat_seq_idx ON messages (chat_id, chat_seq DESC);
CREATE INDEX messages_sender_idx ON messages (sender_id, created_at DESC);

CREATE TABLE device_outbox (
    device_id  text NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    seq        bigint NOT NULL,
    event_id   text NOT NULL,
    type       text NOT NULL,
    chat_id    text,
    payload    jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (device_id, seq)
);
CREATE INDEX device_outbox_created_idx ON device_outbox (created_at);

-- +goose Down
DROP TABLE IF EXISTS device_outbox;
DROP TABLE IF EXISTS messages;
DROP TABLE IF EXISTS chat_members;
DROP TABLE IF EXISTS chats;
DROP TABLE IF EXISTS refresh_tokens;
DROP TABLE IF EXISTS sessions;
DROP TABLE IF EXISTS devices;
DROP TABLE IF EXISTS users;
