-- +goose Up
-- A profile photo is public by definition, so it lives in the same public
-- media table as feed attachments instead of inventing a second blob pipeline.
-- The column is nullable: "no photo" is a real state, not an empty string.
ALTER TABLE users ADD COLUMN IF NOT EXISTS avatar_media_id text
    REFERENCES feed_media (id) ON DELETE SET NULL;

-- When the username last changed. The handle is an identity, not a nickname:
-- keeping the timestamp lets the client show "changed recently" and lets
-- moderation spot an account that cycles handles to dodge a report.
ALTER TABLE users ADD COLUMN IF NOT EXISTS username_changed_at timestamptz;

-- Chat list preferences are per member, not per chat: two people in the same
-- dialog can pin or mute it independently. NULL muted_until means "loud";
-- NULL pinned_at means "not pinned".
ALTER TABLE chat_members ADD COLUMN IF NOT EXISTS pinned_at timestamptz;
ALTER TABLE chat_members ADD COLUMN IF NOT EXISTS muted_until timestamptz;

-- One reaction per person per message, which is how a private chat reads.
-- Changing the emoji replaces the previous one; removing it deletes the row.
-- The emoji is opaque to the server: it is not rendered, indexed or counted
-- as text, only stored and returned.
CREATE TABLE IF NOT EXISTS message_reactions (
    message_id text        NOT NULL REFERENCES messages (id) ON DELETE CASCADE,
    user_id    text        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    emoji      text        NOT NULL CHECK (char_length(emoji) BETWEEN 1 AND 16),
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (message_id, user_id)
);

CREATE INDEX IF NOT EXISTS message_reactions_message_idx
    ON message_reactions (message_id);

-- Handles that must never belong to a person: they read as the service itself
-- and are the first thing an impersonator tries. The Go validator checks the
-- same list; the database function is the second lock, so a future handler
-- that forgets to call the validator still cannot hand out "support".
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION nexus_reserved_username(name text) RETURNS boolean AS $$
    SELECT lower(regexp_replace(coalesce(name, ''), '[^a-zA-Z0-9]', '', 'g')) IN (
        'nexus', 'nexusgram', 'nexusofficial', 'nexussupport', 'nexussecurity', 'nexusteam',
        'nexusadmin', 'nexushelp', 'support', 'security', 'admin', 'administrator',
        'moderator', 'official', 'system', 'helpdesk', 'staff', 'root', 'help', 'info',
        'news', 'team', 'mail', 'api', 'www'
    );
$$ LANGUAGE sql IMMUTABLE;
-- +goose StatementEnd

-- +goose Down
DROP INDEX IF EXISTS message_reactions_message_idx;
DROP TABLE IF EXISTS message_reactions;
ALTER TABLE chat_members DROP COLUMN IF EXISTS muted_until;
ALTER TABLE chat_members DROP COLUMN IF EXISTS pinned_at;
ALTER TABLE users DROP COLUMN IF EXISTS username_changed_at;
ALTER TABLE users DROP COLUMN IF EXISTS avatar_media_id;
