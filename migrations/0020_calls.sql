-- +goose Up
-- Call sessions. The backend stores metadata only: who called whom, when, and
-- how it ended. Audio and video travel through the LiveKit SFU; neither the
-- API process nor PostgreSQL ever sees media frames or media keys.
--
-- Status lifecycle for a 1:1 call:
--
--   ringing -> active -> ended                       answered, then hung up
--   ringing -> declined                              callee rejected
--   ringing -> ended   (end_reason = 'canceled')     caller cancelled
--   ringing -> missed  (end_reason = 'timeout')      30s without an answer
--   ringing -> busy    (end_reason = 'busy')         someone was already in a call
--   ringing -> failed  (end_reason = 'failed')       reserved: media/LiveKit failure
--
-- 'ended' is the generic "call took place and is over" terminal status; the
-- end_reason column says how it ended. A busy attempt is recorded so the
-- caller's history shows an honest "busy" entry, but it creates no live call.
CREATE TABLE IF NOT EXISTS calls (
    id             text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    chat_id        text NOT NULL REFERENCES chats (id) ON DELETE CASCADE,
    initiator_id   text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    kind           text NOT NULL CHECK (kind IN ('audio', 'video')),
    status         text NOT NULL DEFAULT 'ringing'
                   CHECK (status IN ('ringing', 'active', 'ended', 'missed', 'declined', 'busy', 'failed')),
    -- The client's idempotency key: a retried create must return the same call
    -- instead of ringing the other side twice.
    client_call_id text NOT NULL,
    started_at     timestamptz NOT NULL DEFAULT now(),
    answered_at    timestamptz,
    ended_at       timestamptz,
    end_reason     text,
    created_at     timestamptz NOT NULL DEFAULT now(),
    -- Every terminal row carries the moment it ended; a live row must not.
    CONSTRAINT calls_ended_at_matches_status CHECK (
        (status IN ('ended', 'missed', 'declined', 'busy', 'failed')) = (ended_at IS NOT NULL)
    ),
    -- Only a call that was answered can have answered_at, and only while it is
    -- or was live.
    CONSTRAINT calls_answered_at_matches_status CHECK (
        answered_at IS NULL OR status IN ('active', 'ended')
    )
);

-- One row per account in the call. The invite rings every device of a callee;
-- device_id records the single device that actually answered/joined.
CREATE TABLE IF NOT EXISTS call_participants (
    call_id    text NOT NULL REFERENCES calls (id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    device_id  text REFERENCES devices (id) ON DELETE SET NULL,
    state      text NOT NULL CHECK (state IN ('invited', 'joined', 'left', 'declined', 'missed')),
    joined_at  timestamptz,
    left_at    timestamptz,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (call_id, user_id)
);

-- Idempotency: at most one call per (initiator, client_call_id). The create
-- handler reads the existing row on a retry and never fans out a second invite.
CREATE UNIQUE INDEX IF NOT EXISTS calls_initiator_client_call_uniq
    ON calls (initiator_id, client_call_id);

-- Busy guarantee: an account may be in at most one live call. 'invited' counts
-- as live so a second caller cannot ring somebody whose phone is already
-- ringing. This is a partial unique index, so a concurrent second create fails
-- with a unique violation at commit time instead of passing a TOCTOU check.
CREATE UNIQUE INDEX IF NOT EXISTS call_participants_live_user_uniq
    ON call_participants (user_id)
    WHERE state IN ('invited', 'joined');

-- History for one chat, newest first.
CREATE INDEX IF NOT EXISTS calls_chat_started_idx ON calls (chat_id, started_at DESC);
-- History for the caller; the callee half uses call_participants_user_idx.
CREATE INDEX IF NOT EXISTS calls_initiator_started_idx ON calls (initiator_id, started_at DESC);
CREATE INDEX IF NOT EXISTS call_participants_user_idx ON call_participants (user_id, call_id);
-- The ringing-timeout sweeper only ever looks at ringing rows.
CREATE INDEX IF NOT EXISTS calls_ringing_started_idx ON calls (started_at) WHERE status = 'ringing';

-- +goose Down
DROP TABLE IF EXISTS call_participants;
DROP TABLE IF EXISTS calls;
