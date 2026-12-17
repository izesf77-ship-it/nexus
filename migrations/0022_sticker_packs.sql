-- +goose Up
-- Sticker pack sync (UserSavedPacks).
--
-- A sticker pack shared in a chat is encrypted on the client with a random
-- 32-byte pack key. The key travels only inside the MLS envelope together with
-- the pack title/author/composition; the server stores an opaque ciphertext
-- bundle and never sees the title, the author name or a single sticker image.
--
-- Access model:
--   * sticker_packs is the shared copy owned by its creator. The bundle is
--     addressed by a per-pack capability token; only SHA-256(token) is stored,
--     so the database (and a backup of it) cannot be used to fetch the pack.
--   * user_saved_packs is the per-user collection: the owner gets a row when
--     the pack is published, a recipient gets one after POST .../save with a
--     valid token. The row is what makes the pack appear on every device of
--     that account after sign-in. pack_key_wrap is the pack key sealed with a
--     key derived from the user's account seed; the server cannot unwrap it.
--   * Deleting a pack marks it deleted and drops the ciphertext; saved rows of
--     other users are kept so their clients can show "unavailable" instead of
--     losing the local copy silently.
--
-- Nothing here touches chat messages, MLS state, uploads or attachments.

CREATE TABLE IF NOT EXISTS sticker_packs (
    id               text PRIMARY KEY,
    owner_id         text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    revision         integer NOT NULL DEFAULT 1,
    share_token_hash bytea NOT NULL,
    storage_key      text NOT NULL DEFAULT '',
    bundle_size      bigint NOT NULL DEFAULT 0,
    bundle_sha256    bytea,
    status           text NOT NULL DEFAULT 'active',
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT sticker_packs_id_len CHECK (char_length(id) BETWEEN 8 AND 64),
    CONSTRAINT sticker_packs_revision_check CHECK (revision >= 1),
    CONSTRAINT sticker_packs_token_hash_len CHECK (octet_length(share_token_hash) = 32),
    CONSTRAINT sticker_packs_bundle_size_check CHECK (bundle_size >= 0 AND bundle_size <= 8388608),
    CONSTRAINT sticker_packs_status_check CHECK (status IN ('active', 'deleted'))
);
CREATE INDEX IF NOT EXISTS sticker_packs_owner_idx
    ON sticker_packs (owner_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS user_saved_packs (
    user_id       text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    pack_id       text NOT NULL REFERENCES sticker_packs(id) ON DELETE CASCADE,
    role          text NOT NULL DEFAULT 'saved',
    pack_key_wrap bytea NOT NULL,
    revision      integer NOT NULL DEFAULT 1,
    saved_at      timestamptz NOT NULL DEFAULT now(),
    updated_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, pack_id),
    CONSTRAINT user_saved_packs_role_check CHECK (role IN ('owner', 'saved')),
    CONSTRAINT user_saved_packs_key_wrap_len CHECK (octet_length(pack_key_wrap) BETWEEN 32 AND 256),
    CONSTRAINT user_saved_packs_revision_check CHECK (revision >= 1)
);
CREATE INDEX IF NOT EXISTS user_saved_packs_pack_idx
    ON user_saved_packs (pack_id);

-- +goose Down
DROP TABLE IF EXISTS user_saved_packs;
DROP TABLE IF EXISTS sticker_packs;
