-- +goose Up
-- POC A load test showed the dispatcher claim query degrading as the outbox
-- grew: min(seq) per device had to walk delivered-but-unacked history. This
-- partial index contains only rows the dispatcher may claim.

CREATE INDEX IF NOT EXISTS device_outbox_claimable_idx
    ON device_outbox (device_id, seq)
    WHERE delivered_at IS NULL AND acked_at IS NULL;

-- +goose Down
DROP INDEX IF EXISTS device_outbox_claimable_idx;
