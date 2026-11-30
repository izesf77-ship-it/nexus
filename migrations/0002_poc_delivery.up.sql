-- +goose Up
-- POC A: delivery bookkeeping on top of the Stage 1 baseline.
-- These columns are additive and do not change the seq/chat_seq semantics.

ALTER TABLE devices
    ADD COLUMN IF NOT EXISTS auth_token_hash bytea;

ALTER TABLE device_outbox
    ADD COLUMN IF NOT EXISTS delivered_at timestamptz,
    ADD COLUMN IF NOT EXISTS acked_at timestamptz,
    ADD COLUMN IF NOT EXISTS attempts integer NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS next_attempt_at timestamptz NOT NULL DEFAULT now(),
    ADD COLUMN IF NOT EXISTS claimed_at timestamptz,
    ADD COLUMN IF NOT EXISTS claimed_by text;

CREATE INDEX IF NOT EXISTS device_outbox_pending_idx
    ON device_outbox (next_attempt_at)
    WHERE delivered_at IS NULL AND acked_at IS NULL;

CREATE INDEX IF NOT EXISTS devices_auth_token_idx
    ON devices (auth_token_hash)
    WHERE revoked_at IS NULL;

-- +goose Down
DROP INDEX IF EXISTS devices_auth_token_idx;
DROP INDEX IF EXISTS device_outbox_pending_idx;

ALTER TABLE device_outbox
    DROP COLUMN IF EXISTS delivered_at,
    DROP COLUMN IF EXISTS acked_at,
    DROP COLUMN IF EXISTS attempts,
    DROP COLUMN IF EXISTS next_attempt_at,
    DROP COLUMN IF EXISTS claimed_at,
    DROP COLUMN IF EXISTS claimed_by;

ALTER TABLE devices
    DROP COLUMN IF EXISTS auth_token_hash;
