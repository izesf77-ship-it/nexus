-- +goose Up
-- There is no backfill. Deadlines are immutable snapshots of the author's
-- setting, scheduled in the same transaction that inserts the envelope.
CREATE TABLE nexus_outgoing_policy (
    chat_id text NOT NULL,
    user_id text NOT NULL,
    days integer NOT NULL CHECK (days IN (1, 7, 30)),
    PRIMARY KEY (chat_id, user_id),
    FOREIGN KEY (chat_id, user_id) REFERENCES chat_members(chat_id, user_id) ON DELETE CASCADE
);
CREATE TABLE nexus_message_expiry (
    message_id text PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
    due_at timestamptz NOT NULL
);
CREATE INDEX nexus_message_expiry_due ON nexus_message_expiry (due_at, message_id);
-- +goose StatementBegin
CREATE FUNCTION nexus_schedule_expiry() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO nexus_message_expiry (message_id, due_at)
        SELECT NEW.id, NEW.created_at + (p.days * interval '24 hours')
          FROM nexus_outgoing_policy p
         WHERE p.chat_id=NEW.chat_id AND p.user_id=NEW.sender_id;
    RETURN NEW;
END $$;
-- +goose StatementEnd
CREATE TRIGGER nexus_schedule_outgoing AFTER INSERT ON messages
    FOR EACH ROW WHEN (NEW.type='mls_application') EXECUTE FUNCTION nexus_schedule_expiry();

-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
 IF EXISTS (SELECT 1 FROM nexus_message_expiry) OR EXISTS (SELECT 1 FROM nexus_outgoing_policy) THEN
   RAISE EXCEPTION 'Active outgoing timers must be handled explicitly before rollback';
 END IF;
END $$;
-- +goose StatementEnd
DROP TRIGGER nexus_schedule_outgoing ON messages;
DROP FUNCTION nexus_schedule_expiry();
DROP TABLE nexus_message_expiry, nexus_outgoing_policy;
