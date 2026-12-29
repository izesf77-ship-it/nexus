-- +goose Up
-- Opaque account snapshot. No message, chat, folder or sticker identifiers.
CREATE TABLE nexus_private_workspace (
    user_id text PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    revision bigint NOT NULL CHECK (revision > 0),
    sealed bytea NOT NULL CHECK (octet_length(sealed) BETWEEN 34 AND 524288)
);

-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
 IF EXISTS (SELECT 1 FROM nexus_private_workspace) THEN
   RAISE EXCEPTION 'Back up and explicitly archive encrypted workspaces before rollback';
 END IF;
END $$;
-- +goose StatementEnd
DROP TABLE nexus_private_workspace;
