-- +goose Up
-- Delivery receipts answer one question per chat: "what is the highest
-- message sequence that reached the other side?" The outbox knows when an
-- event was written to a device socket, but it stores per-device sequence
-- numbers, which are not comparable across devices. chat_seq is the shared
-- coordinate, so it is denormalised onto the outbox row instead of being dug
-- out of JSON on every chat list load.
ALTER TABLE device_outbox ADD COLUMN IF NOT EXISTS chat_seq bigint;

CREATE INDEX IF NOT EXISTS device_outbox_chat_seq_idx
    ON device_outbox (chat_id, chat_seq)
    WHERE chat_seq IS NOT NULL;

-- "Delivered" is per user, not per device: a message that reached the phone is
-- delivered even if the tablet is asleep. Keeping the high-water mark in its
-- own table makes the chat list a single indexed lookup instead of a scan over
-- every outbox row the conversation ever produced.
CREATE TABLE IF NOT EXISTS delivery_state (
    chat_id       text        NOT NULL REFERENCES chats (id) ON DELETE CASCADE,
    user_id       text        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    delivered_seq bigint      NOT NULL DEFAULT 0,
    updated_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (chat_id, user_id)
);

-- +goose Down
DROP TABLE IF EXISTS delivery_state;
DROP INDEX IF EXISTS device_outbox_chat_seq_idx;
ALTER TABLE device_outbox DROP COLUMN IF EXISTS chat_seq;
