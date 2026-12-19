-- +goose Up
-- avatar_media_id stays the authoritative first photo, including for old clients.
-- Only the ordered secondary IDs are new. No old/deleted photos are republished.
ALTER TABLE users ADD COLUMN profile_photo_ids text[] NOT NULL DEFAULT '{}',
    ADD CONSTRAINT profile_photo_limit CHECK (
        cardinality(profile_photo_ids) <= 19 AND
        (avatar_media_id IS NOT NULL OR cardinality(profile_photo_ids) = 0) AND
        NOT (avatar_media_id = ANY(profile_photo_ids)) AND
        array_position(profile_photo_ids, NULL) IS NULL
    );

-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
    LOCK TABLE users IN ACCESS EXCLUSIVE MODE;
    IF EXISTS (SELECT 1 FROM users WHERE cardinality(profile_photo_ids) <> 0) THEN
        RAISE EXCEPTION 'Profile galleries are in use. Preserve or migrate secondary photos before rollback.';
    END IF;
    ALTER TABLE users DROP COLUMN profile_photo_ids;
END $$;
-- +goose StatementEnd
