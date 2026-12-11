-- +goose Up
-- Presence. Two separate facts used to live under one name: devices.last_seen_at
-- is transport activity of one device, users.last_seen_at is the last moment
-- the account was reachable at all. Presence APIs expose the account-level one.
--
-- privacy values:
--   all      -- anybody who can see the profile may see online/exact last seen
--   contacts -- only people the owner has added to their contacts see it
--   nobody   -- online is still visible, exact last seen is replaced by a bucket
--
-- A per-person exception always wins over the account-wide setting for that
-- person: 'always' grants full visibility, 'never' forces "offline" with a
-- coarse last seen. Exceptions are keyed by the owner whose presence is being
-- watched, so an outsider cannot grant themselves visibility.
ALTER TABLE users
    ADD COLUMN IF NOT EXISTS last_seen_at timestamptz,
    ADD COLUMN IF NOT EXISTS presence_privacy text NOT NULL DEFAULT 'all'
        CHECK (presence_privacy IN ('all', 'contacts', 'nobody'));

CREATE TABLE IF NOT EXISTS presence_exceptions (
    owner_id   text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    visibility text NOT NULL CHECK (visibility IN ('always', 'never')),
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (owner_id, user_id)
);

-- +goose Down
DROP TABLE IF EXISTS presence_exceptions;
ALTER TABLE users
    DROP COLUMN IF EXISTS presence_privacy,
    DROP COLUMN IF EXISTS last_seen_at;
