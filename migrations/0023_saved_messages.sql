ALTER TABLE chats ADD COLUMN IF NOT EXISTS saved boolean NOT NULL DEFAULT false
    CHECK (NOT saved OR (type = 'group' AND created_by IS NOT NULL AND encryption = 'mls'));
CREATE UNIQUE INDEX IF NOT EXISTS chats_saved_owner ON chats (created_by) WHERE saved;
