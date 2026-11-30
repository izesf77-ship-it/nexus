-- +goose Up
-- Stage 4 MVP: recovery credentials and attachment scoping.

ALTER TABLE users
    ADD COLUMN IF NOT EXISTS recovery_hash bytea,
    ADD COLUMN IF NOT EXISTS recovery_salt bytea;

ALTER TABLE uploads
    ADD COLUMN IF NOT EXISTS chat_id text REFERENCES chats(id) ON DELETE CASCADE;

CREATE INDEX IF NOT EXISTS uploads_chat_idx ON uploads (chat_id) WHERE status = 'complete';

-- +goose Down
DROP INDEX IF EXISTS uploads_chat_idx;
ALTER TABLE uploads DROP COLUMN IF EXISTS chat_id;
ALTER TABLE users DROP COLUMN IF EXISTS recovery_salt, DROP COLUMN IF EXISTS recovery_hash;
