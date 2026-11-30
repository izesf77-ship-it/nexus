-- +goose Up
-- POC A found that Stage 1 defined device_outbox.seq but no per-device counter
-- on devices. The counter is required to allocate seq in the same transaction
-- as the message; see docs/stage2/POC_MESSAGE_DELIVERY.md.

ALTER TABLE devices
    ADD COLUMN IF NOT EXISTS last_seq bigint NOT NULL DEFAULT 0;

-- +goose Down
ALTER TABLE devices
    DROP COLUMN IF EXISTS last_seq;
