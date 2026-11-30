-- +goose Up
-- Stage 3: maintenance needs an efficient way to find acknowledged events.

CREATE INDEX IF NOT EXISTS device_outbox_acked_idx
    ON device_outbox (acked_at)
    WHERE acked_at IS NOT NULL;

-- +goose Down
DROP INDEX IF EXISTS device_outbox_acked_idx;
