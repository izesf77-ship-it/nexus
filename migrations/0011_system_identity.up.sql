-- +goose Up
-- One official NEXUS account, one system chat per person, and a durable queue
-- of server-authored notices.
--
-- The account is not a special case in the client: it is a normal row in
-- users with a fixed identifier and a flag. What makes it official is that
-- nobody can authenticate as it (no recovery hash, no sessions), nobody else
-- may hold the reserved name, and only it may carry the verified badge.

ALTER TABLE users ADD COLUMN IF NOT EXISTS is_system boolean NOT NULL DEFAULT false;
ALTER TABLE users ADD COLUMN IF NOT EXISTS verified boolean NOT NULL DEFAULT false;

-- At most one system account, ever.
CREATE UNIQUE INDEX IF NOT EXISTS users_single_system_idx ON users (is_system) WHERE is_system;

-- The badge is a server fact, not a client decoration.
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_verified_is_system_check;
ALTER TABLE users ADD CONSTRAINT users_verified_is_system_check
    CHECK (NOT verified OR is_system);

-- Reserved names cannot be registered by people, in any case and with any
-- separators: "NEXUS", "nexus_", "n.e.x.u.s" all normalise to the same word.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION nexus_reserved_username(name text) RETURNS boolean AS $$
    SELECT lower(regexp_replace(coalesce(name, ''), '[^a-zA-Z0-9]', '', 'g')) IN (
        'nexus', 'nexusofficial', 'nexussupport', 'nexussecurity', 'nexusteam',
        'nexusadmin', 'nexushelp', 'support', 'security', 'admin',
        'administrator', 'moderator', 'official', 'system', 'helpdesk', 'staff'
    );
$$ LANGUAGE sql IMMUTABLE;
-- +goose StatementEnd

-- The identity guard. It fires on insert and on every update that could
-- change who the account claims to be, so a bug in one handler cannot create
-- a second "NEXUS" or turn an ordinary account into an official one.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION nexus_guard_system_identity() RETURNS trigger AS $$
BEGIN
    IF NEW.is_system THEN
        IF NEW.id <> '00000000000000000000000000' THEN
            RAISE EXCEPTION 'the system account must use the reserved id'
                USING ERRCODE = '23514';
        END IF;
        IF lower(coalesce(NEW.username, '')) <> 'nexus' THEN
            RAISE EXCEPTION 'the system account must be named nexus'
                USING ERRCODE = '23514';
        END IF;
    ELSIF nexus_reserved_username(NEW.username) THEN
        RAISE EXCEPTION 'username is reserved' USING ERRCODE = '23514';
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.is_system AND NOT NEW.is_system THEN
        RAISE EXCEPTION 'the system account cannot be demoted' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;
-- +goose StatementEnd

DROP TRIGGER IF EXISTS users_guard_system_identity ON users;
CREATE TRIGGER users_guard_system_identity
    BEFORE INSERT OR UPDATE OF username, is_system, verified ON users
    FOR EACH ROW EXECUTE FUNCTION nexus_guard_system_identity();

-- A system chat is a chat with NEXUS. It carries server-authored notices and
-- no user content, so it is explicitly not an MLS group: claiming end-to-end
-- encryption over a message the server writes would be a lie. User-to-user
-- chats keep encryption = 'mls'; nothing here touches them.
ALTER TABLE chats DROP CONSTRAINT IF EXISTS chats_type_check;
ALTER TABLE chats ADD CONSTRAINT chats_type_check
    CHECK (type IN ('direct', 'group', 'channel', 'support', 'system'));

CREATE TABLE IF NOT EXISTS system_chats (
    chat_id    text PRIMARY KEY REFERENCES chats (id) ON DELETE CASCADE,
    user_id    text NOT NULL UNIQUE REFERENCES users (id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now()
);

-- "Нельзя случайно удалить системный чат": a soft delete is refused outright,
-- and a hard delete of the chat is refused while its owner still exists.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION nexus_guard_system_chat_delete() RETURNS trigger AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM users u WHERE u.id = OLD.user_id) THEN
        RAISE EXCEPTION 'the system chat cannot be deleted' USING ERRCODE = '23514';
    END IF;
    RETURN OLD;
END;
$$ LANGUAGE plpgsql;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION nexus_guard_system_chat_soft_delete() RETURNS trigger AS $$
BEGIN
    RAISE EXCEPTION 'the system chat cannot be deleted' USING ERRCODE = '23514';
END;
$$ LANGUAGE plpgsql;
-- +goose StatementEnd

DROP TRIGGER IF EXISTS system_chats_guard_delete ON system_chats;
CREATE TRIGGER system_chats_guard_delete
    BEFORE DELETE ON system_chats
    FOR EACH ROW EXECUTE FUNCTION nexus_guard_system_chat_delete();

DROP TRIGGER IF EXISTS chats_guard_system_delete ON chats;
CREATE TRIGGER chats_guard_system_delete
    BEFORE UPDATE OF deleted_at ON chats
    FOR EACH ROW
    WHEN (OLD.type = 'system' AND NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL)
    EXECUTE FUNCTION nexus_guard_system_chat_soft_delete();

-- The transactional outbox for server notices. A row here is the intent to
-- deliver; the message and the per-device outbox entries are written in the
-- same transaction that marks it delivered. A crash between the two rolls
-- back both, and the worker retries. The dedupe key is what makes a repeated
-- event (a retried webhook, a re-run of a broadcast) a no-op instead of a
-- second card in the chat.
CREATE TABLE IF NOT EXISTS system_events (
    id           text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    user_id      text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    kind         text NOT NULL,
    title        text NOT NULL,
    body         text NOT NULL,
    payload      jsonb NOT NULL DEFAULT '{}'::jsonb,
    dedupe_key   text NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    delivered_at timestamptz,
    message_id   text,
    UNIQUE (user_id, dedupe_key)
);
CREATE INDEX IF NOT EXISTS system_events_pending_idx
    ON system_events (created_at) WHERE delivered_at IS NULL;
CREATE INDEX IF NOT EXISTS system_events_user_idx
    ON system_events (user_id, created_at DESC);

-- Broadcasts are drafted, previewed, counted and only then queued. Nothing is
-- sent by the draft endpoint; the confirm endpoint is a separate, explicit
-- decision.
CREATE TABLE IF NOT EXISTS broadcasts (
    id              text PRIMARY KEY,
    title           text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 120),
    body            text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 4000),
    link_url        text,
    audience        text NOT NULL DEFAULT 'all' CHECK (audience IN ('all', 'active', 'new')),
    status          text NOT NULL DEFAULT 'draft'
                    CHECK (status IN ('draft', 'queued', 'sending', 'sent', 'cancelled')),
    created_by      text NOT NULL DEFAULT 'admin',
    created_at      timestamptz NOT NULL DEFAULT now(),
    queued_at       timestamptz,
    sent_at         timestamptz,
    recipient_count integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS broadcast_recipients (
    broadcast_id text NOT NULL REFERENCES broadcasts (id) ON DELETE CASCADE,
    user_id      text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    enqueued_at  timestamptz,
    PRIMARY KEY (broadcast_id, user_id)
);

-- The one official account. Fixed id, fixed name, no recovery credential:
-- there is no path through /v1/auth/login that could ever authenticate as it.
INSERT INTO users (id, username, display_name, bio, status, is_system, verified)
VALUES ('00000000000000000000000000', 'nexus', 'NEXUS',
        'Официальный аккаунт NEXUS. Уведомления безопасности и объявления сервиса.',
        'active', true, true)
ON CONFLICT (id) DO UPDATE
    SET is_system = true, verified = true, status = 'active';

-- The system account needs a device row to be the sender of a message:
-- messages.sender_device_id is a foreign key. The row is never used to
-- authenticate — no session can be created for a user with no recovery hash.
INSERT INTO devices (id, user_id, platform, name)
VALUES ('00000000000000000000000001', '00000000000000000000000000', 'web', 'NEXUS Service')
ON CONFLICT (id) DO NOTHING;

-- +goose Down
DROP TABLE IF EXISTS broadcast_recipients;
DROP TABLE IF EXISTS broadcasts;
DROP TABLE IF EXISTS system_events;
DROP TRIGGER IF EXISTS chats_guard_system_delete ON chats;
DROP TRIGGER IF EXISTS system_chats_guard_delete ON system_chats;
-- The chats rows have to go before the old CHECK can be restored: they carry
-- type = 'system', which the schema without this migration does not allow.
-- They hold no user content — the channel is read-only and every message in it
-- was written by the server — so this drops notices, not conversations. The
-- guards are already gone by now, otherwise the cascade from chats to
-- system_chats would refuse the delete.
DELETE FROM chats WHERE type = 'system';
DROP TABLE IF EXISTS system_chats;
DROP FUNCTION IF EXISTS nexus_guard_system_chat_delete();
DROP FUNCTION IF EXISTS nexus_guard_system_chat_soft_delete();
ALTER TABLE chats DROP CONSTRAINT IF EXISTS chats_type_check;
ALTER TABLE chats ADD CONSTRAINT chats_type_check
    CHECK (type IN ('direct', 'group', 'channel', 'support'));
DELETE FROM devices WHERE id = '00000000000000000000000001';
DELETE FROM users WHERE id = '00000000000000000000000000';
DROP TRIGGER IF EXISTS users_guard_system_identity ON users;
DROP FUNCTION IF EXISTS nexus_guard_system_identity();
DROP FUNCTION IF EXISTS nexus_reserved_username(text);
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_verified_is_system_check;
DROP INDEX IF EXISTS users_single_system_idx;
ALTER TABLE users DROP COLUMN IF EXISTS verified;
ALTER TABLE users DROP COLUMN IF EXISTS is_system;
