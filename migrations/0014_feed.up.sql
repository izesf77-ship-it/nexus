-- +goose Up
-- NEXUS FEED: public social layer.
--
-- This is deliberately a separate trust domain from E2EE chats. Nothing here
-- is encrypted: a post is public by definition, the server must be able to
-- rank, search and moderate it, and a "secret" post that the server can read
-- would be a lie told in the UI. Private conversations stay in `messages`
-- under MLS; this schema never touches them.

CREATE TABLE IF NOT EXISTS feed_media (
    id          text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    owner_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    kind        text NOT NULL CHECK (kind IN ('image', 'video')),
    mime        text NOT NULL,
    bytes       bigint NOT NULL CHECK (bytes > 0),
    width       integer,
    height      integer,
    duration_ms integer,
    storage_key text NOT NULL,
    status      text NOT NULL DEFAULT 'ready' CHECK (status IN ('ready', 'deleted')),
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS feed_media_owner_idx ON feed_media (owner_id, created_at DESC);

-- A cover image for a public profile. Nullable: most people never set one.
ALTER TABLE users ADD COLUMN IF NOT EXISTS banner_media_id text;
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_banner_media_fk;
ALTER TABLE users ADD CONSTRAINT users_banner_media_fk
    FOREIGN KEY (banner_media_id) REFERENCES feed_media(id) ON DELETE SET NULL;

CREATE TABLE IF NOT EXISTS feed_channels (
    id              text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    owner_id        text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    handle          text NOT NULL CHECK (handle ~ '^[a-z0-9_]{3,32}$'),
    title           text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 64),
    description     text NOT NULL DEFAULT '' CHECK (char_length(description) <= 512),
    avatar_media_id text REFERENCES feed_media(id) ON DELETE SET NULL,
    banner_media_id text REFERENCES feed_media(id) ON DELETE SET NULL,
    is_private      boolean NOT NULL DEFAULT false,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS feed_channels_handle_idx ON feed_channels (lower(handle));

CREATE TABLE IF NOT EXISTS feed_channel_admins (
    channel_id text NOT NULL REFERENCES feed_channels(id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    role       text NOT NULL CHECK (role IN ('owner', 'admin', 'editor')),
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (channel_id, user_id)
);

-- `verified` on users is reserved for the single system account by a constraint
-- from 0011. Public verification is a separate grant, so the old guarantee
-- ("only NEXUS carries the badge") stays true and a moderator cannot turn it
-- into a decoration by accident.
CREATE TABLE IF NOT EXISTS feed_verifications (
    subject_type text NOT NULL CHECK (subject_type IN ('user', 'channel')),
    subject_id   text NOT NULL,
    label        text NOT NULL DEFAULT '' CHECK (char_length(label) <= 48),
    granted_by   text REFERENCES users(id) ON DELETE SET NULL,
    granted_at   timestamptz NOT NULL DEFAULT now(),
    revoked_at   timestamptz,
    PRIMARY KEY (subject_type, subject_id)
);

CREATE TABLE IF NOT EXISTS posts (
    id             text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    author_id      text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    channel_id     text REFERENCES feed_channels(id) ON DELETE CASCADE,
    kind           text NOT NULL DEFAULT 'post'
                   CHECK (kind IN ('post', 'reply', 'quote', 'repost')),
    body           text NOT NULL DEFAULT '' CHECK (char_length(body) <= 4000),
    repost_of      text REFERENCES posts(id) ON DELETE CASCADE,
    reply_to       text REFERENCES posts(id) ON DELETE CASCADE,
    root_id        text REFERENCES posts(id) ON DELETE CASCADE,
    depth          integer NOT NULL DEFAULT 0 CHECK (depth BETWEEN 0 AND 3),
    lang           text NOT NULL DEFAULT 'ru' CHECK (lang ~ '^[a-z]{2}$'),
    topics         text[] NOT NULL DEFAULT '{}',
    link_url       text,
    client_post_id text,
    pinned         boolean NOT NULL DEFAULT false,
    like_count     integer NOT NULL DEFAULT 0 CHECK (like_count >= 0),
    reply_count    integer NOT NULL DEFAULT 0 CHECK (reply_count >= 0),
    repost_count   integer NOT NULL DEFAULT 0 CHECK (repost_count >= 0),
    bookmark_count integer NOT NULL DEFAULT 0 CHECK (bookmark_count >= 0),
    score          double precision NOT NULL DEFAULT 0,
    edited_at      timestamptz,
    deleted_at     timestamptz,
    created_at     timestamptz NOT NULL DEFAULT now(),

    -- Shape rules that the database can enforce without knowing the product:
    -- a reply has a parent, a repost has a source, a plain post has neither.
    CONSTRAINT posts_reply_shape CHECK (
        (kind = 'reply' AND reply_to IS NOT NULL AND repost_of IS NULL) OR
        (kind = 'repost' AND repost_of IS NOT NULL AND reply_to IS NULL AND body = '') OR
        (kind = 'quote' AND repost_of IS NOT NULL AND reply_to IS NULL) OR
        (kind = 'post' AND reply_to IS NULL AND repost_of IS NULL)
    ),
    CONSTRAINT posts_depth_shape CHECK (
        (kind = 'reply' AND depth BETWEEN 1 AND 3) OR
        (kind <> 'reply' AND depth = 0)
    )
);

-- Double-tap protection lives in the database, not in a disabled button:
-- the same client_post_id can only ever create one post per author.
CREATE UNIQUE INDEX IF NOT EXISTS posts_idempotency_idx
    ON posts (author_id, client_post_id) WHERE client_post_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS posts_timeline_idx
    ON posts (created_at DESC, id DESC)
    WHERE deleted_at IS NULL AND kind <> 'reply';
CREATE INDEX IF NOT EXISTS posts_author_idx
    ON posts (author_id, created_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS posts_channel_idx
    ON posts (channel_id, created_at DESC) WHERE deleted_at IS NULL AND channel_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS posts_thread_idx
    ON posts (root_id, created_at) WHERE deleted_at IS NULL AND kind = 'reply';
CREATE INDEX IF NOT EXISTS posts_topics_idx ON posts USING GIN (topics);

CREATE UNIQUE INDEX IF NOT EXISTS posts_one_pinned_user_idx
    ON posts (author_id) WHERE pinned AND channel_id IS NULL AND deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS posts_one_pinned_channel_idx
    ON posts (channel_id) WHERE pinned AND channel_id IS NOT NULL AND deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS posts_unique_repost_idx
    ON posts (author_id, repost_of) WHERE kind = 'repost' AND deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS post_media (
    post_id  text NOT NULL REFERENCES posts(id) ON DELETE CASCADE,
    position smallint NOT NULL CHECK (position BETWEEN 0 AND 3),
    media_id text NOT NULL REFERENCES feed_media(id) ON DELETE CASCADE,
    alt      text NOT NULL DEFAULT '' CHECK (char_length(alt) <= 280),
    PRIMARY KEY (post_id, position)
);
CREATE INDEX IF NOT EXISTS post_media_media_idx ON post_media (media_id);

CREATE TABLE IF NOT EXISTS post_likes (
    post_id    text NOT NULL REFERENCES posts(id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (post_id, user_id)
);
CREATE INDEX IF NOT EXISTS post_likes_user_idx ON post_likes (user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS post_bookmarks (
    post_id    text NOT NULL REFERENCES posts(id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (post_id, user_id)
);
CREATE INDEX IF NOT EXISTS post_bookmarks_user_idx ON post_bookmarks (user_id, created_at DESC);

-- One follow table for people and channels. A polymorphic target keeps the
-- social graph in one place; integrity for the target is enforced by the
-- insert path, which resolves the id before writing.
CREATE TABLE IF NOT EXISTS feed_follows (
    follower_id text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    target_type text NOT NULL CHECK (target_type IN ('user', 'channel')),
    target_id   text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (follower_id, target_type, target_id)
);
CREATE INDEX IF NOT EXISTS feed_follows_target_idx ON feed_follows (target_type, target_id);

CREATE TABLE IF NOT EXISTS hashtags (
    tag        text PRIMARY KEY CHECK (tag ~ '^[a-z0-9_]{1,64}$'),
    post_count integer NOT NULL DEFAULT 0 CHECK (post_count >= 0),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS hashtags_popular_idx ON hashtags (post_count DESC);

CREATE TABLE IF NOT EXISTS post_hashtags (
    post_id text NOT NULL REFERENCES posts(id) ON DELETE CASCADE,
    tag     text NOT NULL REFERENCES hashtags(tag) ON DELETE CASCADE,
    PRIMARY KEY (post_id, tag)
);
CREATE INDEX IF NOT EXISTS post_hashtags_tag_idx ON post_hashtags (tag, post_id);

CREATE TABLE IF NOT EXISTS feed_preferences (
    user_id         text PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    interests       text[] NOT NULL DEFAULT '{}',
    languages       text[] NOT NULL DEFAULT '{ru}',
    recommendations boolean NOT NULL DEFAULT true,
    autoplay        text NOT NULL DEFAULT 'wifi' CHECK (autoplay IN ('never', 'wifi', 'always')),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

-- Negative and positive signals. Kept apart from `reports`: "show me less of
-- this" is a preference, not an accusation, and must not create a moderation
-- case against the author.
CREATE TABLE IF NOT EXISTS feed_feedback (
    user_id     text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    target_type text NOT NULL CHECK (target_type IN ('post', 'author', 'channel', 'topic')),
    target_id   text NOT NULL,
    kind        text NOT NULL CHECK (kind IN ('not_interested', 'less', 'more', 'mute', 'report')),
    created_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, target_type, target_id, kind)
);
CREATE INDEX IF NOT EXISTS feed_feedback_user_idx ON feed_feedback (user_id, kind);

CREATE TABLE IF NOT EXISTS feed_notifications (
    id         text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    actor_id   text REFERENCES users(id) ON DELETE SET NULL,
    kind       text NOT NULL CHECK (kind IN ('follow', 'like', 'reply', 'repost', 'mention', 'post')),
    post_id    text REFERENCES posts(id) ON DELETE CASCADE,
    body       text NOT NULL DEFAULT '',
    read_at    timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS feed_notifications_user_idx
    ON feed_notifications (user_id, created_at DESC);
-- The same actor cannot produce the same event on the same post twice while
-- the first one is still unread. This is what stops "100 likes = 100 pushes".
CREATE UNIQUE INDEX IF NOT EXISTS feed_notifications_dedupe_idx
    ON feed_notifications (user_id, actor_id, kind, coalesce(post_id, ''))
    WHERE read_at IS NULL;

-- Transactional outbox for fan-out (push, channel delivery). Written in the
-- same transaction as the post; a worker may consume it later. It exists now
-- so a future notifier does not have to reconstruct history from counters.
CREATE TABLE IF NOT EXISTS feed_events (
    id           bigserial PRIMARY KEY,
    kind         text NOT NULL,
    actor_id     text REFERENCES users(id) ON DELETE SET NULL,
    post_id      text REFERENCES posts(id) ON DELETE CASCADE,
    payload      jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at   timestamptz NOT NULL DEFAULT now(),
    processed_at timestamptz
);
CREATE INDEX IF NOT EXISTS feed_events_pending_idx
    ON feed_events (id) WHERE processed_at IS NULL;

-- +goose Down
DROP TABLE IF EXISTS feed_events;
DROP TABLE IF EXISTS feed_notifications;
DROP TABLE IF EXISTS feed_feedback;
DROP TABLE IF EXISTS feed_preferences;
DROP TABLE IF EXISTS post_hashtags;
DROP TABLE IF EXISTS hashtags;
DROP TABLE IF EXISTS feed_follows;
DROP TABLE IF EXISTS post_bookmarks;
DROP TABLE IF EXISTS post_likes;
DROP TABLE IF EXISTS post_media;
DROP TABLE IF EXISTS posts;
DROP TABLE IF EXISTS feed_verifications;
DROP TABLE IF EXISTS feed_channel_admins;
DROP TABLE IF EXISTS feed_channels;
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_banner_media_fk;
ALTER TABLE users DROP COLUMN IF EXISTS banner_media_id;
DROP TABLE IF EXISTS feed_media;
