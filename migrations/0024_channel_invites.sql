-- +goose Up
-- One active, expiring, single-use invitation per channel.
CREATE TABLE feed_channel_invites (
    channel_id text PRIMARY KEY REFERENCES feed_channels(id) ON DELETE CASCADE,
    issued_by text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    code_hash bytea UNIQUE NOT NULL CHECK (octet_length(code_hash) = 32),
    expires_at timestamptz NOT NULL
);

-- +goose Down
DROP TABLE feed_channel_invites;
