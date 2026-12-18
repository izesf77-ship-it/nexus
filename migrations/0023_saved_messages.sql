-- +goose Up
ALTER TABLE chats ADD COLUMN IF NOT EXISTS saved boolean NOT NULL DEFAULT false
    CHECK (NOT saved OR (type = 'group' AND created_by IS NOT NULL AND encryption = 'mls'));
CREATE UNIQUE INDEX IF NOT EXISTS chats_saved_owner ON chats (created_by) WHERE saved;

-- +goose Down
-- An existing private notebook must never silently become an ordinary group.
-- +goose StatementBegin
DO $$
BEGIN
    LOCK TABLE chats IN ACCESS EXCLUSIVE MODE;
    IF EXISTS (SELECT 1 FROM chats WHERE saved) THEN
        RAISE EXCEPTION 'Cannot remove saved-chat privacy guard while notebooks exist';
    END IF;
END $$;
-- +goose StatementEnd
DROP INDEX IF EXISTS chats_saved_owner;
ALTER TABLE chats DROP COLUMN IF EXISTS saved;
