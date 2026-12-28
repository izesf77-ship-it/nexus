-- +goose Up
-- Only the offline, reviewed importer writes public tables. Private packs never
-- enter these tables. Revisions and immutable blobs allow safe rolling updates.
CREATE TABLE nexus_sticker_assets (
    digest text PRIMARY KEY CHECK (digest ~ '^[0-9a-f]{64}$'),
    content bytea NOT NULL CHECK (octet_length(content) BETWEEN 1 AND 524288),
    CHECK (encode(sha256(content),'hex')=digest)
);
CREATE TABLE nexus_sticker_catalog (
    version integer PRIMARY KEY CHECK (version BETWEEN 1 AND 1000000),
    manifest jsonb NOT NULL CHECK (jsonb_typeof(manifest->'packs')='array'
        AND (manifest->>'version')::integer=version AND octet_length(manifest::text)<=4194304),
    published_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE nexus_sticker_library (
    user_id text PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    revision bigint NOT NULL CHECK (revision>0),
    sealed bytea NOT NULL CHECK (octet_length(sealed) BETWEEN 30 AND 131072)
);
-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM nexus_sticker_library) THEN
   RAISE EXCEPTION 'Back up and explicitly archive encrypted sticker libraries before rollback';
 END IF;
END $$;
-- +goose StatementEnd
DROP TABLE nexus_sticker_library, nexus_sticker_catalog, nexus_sticker_assets;
