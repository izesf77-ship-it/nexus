-- +goose Up
-- Stage 6: trust, reports, moderation, appeals.
--
-- Trust is not a hidden social score. It is a small set of observable facts
-- (email proven, account age, upheld reports, rate-limit violations, device
-- attestation) that decide which published limits apply. Every restriction has
-- a code, a human sentence, and an appeal.

CREATE TABLE IF NOT EXISTS account_trust (
    user_id          text PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    score            integer NOT NULL DEFAULT 30 CHECK (score BETWEEN 0 AND 100),
    level            text NOT NULL DEFAULT 'new'
                     CHECK (level IN ('new', 'normal', 'restricted', 'blocked')),
    manual_level     text CHECK (manual_level IN ('new', 'normal', 'restricted', 'blocked')),
    signals          jsonb NOT NULL DEFAULT '{}'::jsonb,
    reason_code      text,
    reason           text,
    restricted_until timestamptz,
    updated_at       timestamptz NOT NULL DEFAULT now()
);

-- Accounts that existed before this system are not re-classified as suspects.
-- They keep the limits they had (none beyond the global ones) and start at
-- normal with a signal that says why.
INSERT INTO account_trust (user_id, score, level, signals, reason_code, reason)
SELECT id, 60, 'normal', '{"grandfathered": true}'::jsonb, 'legacy_account',
       'Аккаунт создан до введения проверки email'
FROM users
ON CONFLICT (user_id) DO NOTHING;

CREATE TABLE IF NOT EXISTS reports (
    id                text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    reporter_id       text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    target_user_id    text REFERENCES users(id) ON DELETE CASCADE,
    target_message_id text,
    chat_id           text REFERENCES chats(id) ON DELETE SET NULL,
    category          text NOT NULL
                      CHECK (category IN ('spam', 'abuse', 'impersonation', 'scam', 'other')),
    note              text CHECK (char_length(note) <= 1000),
    status            text NOT NULL DEFAULT 'open'
                      CHECK (status IN ('open', 'upheld', 'dismissed')),
    created_at        timestamptz NOT NULL DEFAULT now(),
    reviewed_at       timestamptz,
    reviewer          text,
    resolution_note   text,

    CONSTRAINT reports_target_check CHECK (target_user_id IS NOT NULL OR target_message_id IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS reports_status_idx ON reports (status, created_at);
CREATE INDEX IF NOT EXISTS reports_target_idx ON reports (target_user_id, created_at DESC);
-- One report per person per message. Repeated taps must not become a brigade.
CREATE UNIQUE INDEX IF NOT EXISTS reports_once_per_message_idx
    ON reports (reporter_id, target_message_id) WHERE target_message_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS moderation_actions (
    id          text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    user_id     text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    action      text NOT NULL
                CHECK (action IN ('warn', 'restrict', 'block', 'unblock', 'clear')),
    reason_code text NOT NULL,
    note        text CHECK (char_length(note) <= 1000),
    actor       text NOT NULL,
    report_id   text REFERENCES reports(id) ON DELETE SET NULL,
    starts_at   timestamptz NOT NULL DEFAULT now(),
    ends_at     timestamptz,
    created_at  timestamptz NOT NULL DEFAULT now(),
    revoked_at  timestamptz
);
CREATE INDEX IF NOT EXISTS moderation_actions_user_idx
    ON moderation_actions (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS moderation_actions_active_idx
    ON moderation_actions (user_id) WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS appeals (
    id          text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    user_id     text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    action_id   text REFERENCES moderation_actions(id) ON DELETE SET NULL,
    text        text NOT NULL CHECK (char_length(text) BETWEEN 1 AND 2000),
    status      text NOT NULL DEFAULT 'open'
                CHECK (status IN ('open', 'accepted', 'rejected')),
    created_at  timestamptz NOT NULL DEFAULT now(),
    resolved_at timestamptz,
    resolution  text
);
CREATE UNIQUE INDEX IF NOT EXISTS appeals_open_idx
    ON appeals (user_id) WHERE status = 'open';

-- A challenge is a one-use nonce for Apple App Attest. Play Integrity does not
-- need one, but it uses the same endpoint so clients have one flow.
CREATE TABLE IF NOT EXISTS attestation_challenges (
    id         text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    challenge  bytea NOT NULL UNIQUE,
    platform   text NOT NULL,
    expires_at timestamptz NOT NULL,
    used_at    timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS attestation_challenges_expiry_idx
    ON attestation_challenges (expires_at) WHERE used_at IS NULL;

-- +goose Down
DROP INDEX IF EXISTS attestation_challenges_expiry_idx;
DROP TABLE IF EXISTS attestation_challenges;
DROP INDEX IF EXISTS appeals_open_idx;
DROP TABLE IF EXISTS appeals;
DROP INDEX IF EXISTS moderation_actions_active_idx;
DROP INDEX IF EXISTS moderation_actions_user_idx;
DROP TABLE IF EXISTS moderation_actions;
DROP INDEX IF EXISTS reports_once_per_message_idx;
DROP INDEX IF EXISTS reports_target_idx;
DROP INDEX IF EXISTS reports_status_idx;
DROP TABLE IF EXISTS reports;
DROP TABLE IF EXISTS account_trust;
