-- +goose Up
-- Async push delivery (ADR-0009: the notification payload never carries message
-- content). The API does not send a push inside the request that created the
-- message: it writes one row here per recipient device, and a background
-- dispatcher delivers it with retries. A slow or broken provider therefore
-- cannot slow down or fail a message send.
--
-- Privacy invariants enforced by the schema, not just by the Go code:
--   * only opaque ids and the notification kind are stored, never text;
--   * payload has to be a JSON object and may not contain content-like keys;
--   * one device gets at most one row per (kind, opaque ref) thanks to the
--     unique idempotency_key, so a retried HTTP request cannot buzz twice.
--
-- A queued row moves through:
--   pending -> sending -> sent
--                        -> failed -> (next_attempt_at) -> sending -> ...
--                        -> dead
-- "sending" is transient: a dispatcher that died mid-send leaves rows there,
-- and the worker requeues them once claimed_at is older than the stale window.

-- Token metadata the provider needs to address the right backend. The old API
-- handler (PUT /v1/devices/{id}/push-token) keeps working: environment has a
-- default. Clients that can report it should send environment; rows written by
-- an older client default to production + alert push.
ALTER TABLE push_tokens
    ADD COLUMN IF NOT EXISTS environment text NOT NULL DEFAULT 'production'
        CHECK (environment IN ('sandbox', 'production'));

-- PushKit (VoIP) tokens are a *different* token from the alert token that
-- UNUserNotificationCenter returns: iOS registers one of each. push_tokens has
-- device_id as its primary key and the existing handler upserts with
-- `ON CONFLICT (device_id)`, so a second row per device cannot live there
-- without breaking that handler. VoIP tokens therefore get their own table,
-- keyed by device, with the same shape. For the client this is invisible: the
-- same PUT endpoint takes {"voip":true} and the server routes the token here.
--
-- voip flag equivalent: a row in this table *is* the VoIP token. The dispatcher
-- prefers it only for kind = 'call'; missed calls stay on the alert token
-- because iOS shows them as a regular notification.
CREATE TABLE IF NOT EXISTS push_voip_tokens (
    device_id   text PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    provider    text NOT NULL DEFAULT 'apns' CHECK (provider IN ('apns', 'fcm')),
    token       text NOT NULL,
    environment text NOT NULL DEFAULT 'production'
        CHECK (environment IN ('sandbox', 'production')),
    updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS push_notifications (
    id              bigserial PRIMARY KEY,
    user_id         text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    device_id       text NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    kind            text NOT NULL CHECK (kind IN ('message', 'call', 'missed_call')),
    -- chat_id/message_id/call_id are opaque MLS-level identifiers. They are
    -- used for the APNs/FCM custom keys and for cleanup, never for content.
    chat_id         text,
    message_id      text,
    call_id         text,
    -- The exact safe dictionary that was queued (kind + opaque ids). Kept for
    -- observability; the dispatcher rebuilds it from the columns and refuses
    -- to put anything else on the wire.
    payload         jsonb NOT NULL DEFAULT '{}'::jsonb,
    status          text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'sending', 'sent', 'failed', 'dead')),
    attempts        integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    -- Stable per-device dedupe key. Enqueue derives it from the kind and the
    -- opaque event id when the caller does not pass one.
    idempotency_key text NOT NULL
        CHECK (char_length(idempotency_key) BETWEEN 1 AND 256),
    next_attempt_at timestamptz NOT NULL DEFAULT now(),
    claimed_at      timestamptz,
    last_error      text CHECK (char_length(last_error) <= 200),
    created_at      timestamptz NOT NULL DEFAULT now(),
    sent_at         timestamptz,
    CONSTRAINT push_notifications_idempotency_key_key UNIQUE (idempotency_key),
    -- A message push needs the chat and message it points at. A call/missed
    -- call needs its call id. This prevents a row that no client could act on.
    CONSTRAINT push_notifications_refs_check CHECK (
        (kind = 'message' AND chat_id IS NOT NULL
                            AND message_id IS NOT NULL AND call_id IS NULL)
        OR (kind = 'call' AND call_id IS NOT NULL AND message_id IS NULL)
        OR (kind = 'missed_call' AND call_id IS NOT NULL AND message_id IS NULL)
    ),
    -- Defence in depth for the privacy ADR: even a bug that writes column
    -- names like "text" into payload cannot persist a content-ish field.
    CONSTRAINT push_notifications_payload_object_check CHECK (jsonb_typeof(payload) = 'object'),
    CONSTRAINT push_notifications_payload_safe_check CHECK (
        NOT payload ?| ARRAY['text', 'body', 'title', 'ciphertext', 'plaintext',
                             'key', 'keys', 'mls', 'message', 'content']
    )
);

-- Claim query: pending/failed rows that are due, oldest first, with SKIP LOCKED
-- so several workers (and several API instances) never take the same row.
CREATE INDEX IF NOT EXISTS push_notifications_claim_idx
    ON push_notifications (next_attempt_at, id)
    WHERE status IN ('pending', 'failed');

-- A dispatcher that crashes mid-send leaves rows in "sending"; they are found
-- through this index and requeued.
CREATE INDEX IF NOT EXISTS push_notifications_stale_idx
    ON push_notifications (claimed_at)
    WHERE status = 'sending';

CREATE INDEX IF NOT EXISTS push_notifications_user_idx
    ON push_notifications (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS push_notifications_device_idx
    ON push_notifications (device_id, created_at DESC);

-- Maintenance/retention: sent and dead rows are delete candidates.
CREATE INDEX IF NOT EXISTS push_notifications_purge_idx
    ON push_notifications (created_at)
    WHERE status IN ('sent', 'dead');

-- +goose Down
DROP TABLE IF EXISTS push_notifications;
DROP TABLE IF EXISTS push_voip_tokens;
ALTER TABLE push_tokens
    DROP COLUMN IF EXISTS environment;
