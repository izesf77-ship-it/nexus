package mvp

import (
	"context"
	"encoding/json"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

var (
	feedHandleRe  = regexp.MustCompile(`^[a-z0-9_]{3,32}$`)
	feedTopicRe   = regexp.MustCompile(`^[a-z0-9_]{1,32}$`)
	feedHashtagRe = regexp.MustCompile(`#([\p{L}\p{N}_]{1,64})`)
	feedMentionRe = regexp.MustCompile(`@([a-zA-Z0-9_]{3,32})`)
	feedURLRe     = regexp.MustCompile(`https?://[^\s<>"]{4,512}`)
	feedLangRe    = regexp.MustCompile(`^[a-z]{2}$`)
)

type feedCreateRequest struct {
	ClientPostID string   `json:"client_post_id"`
	Body         string   `json:"body"`
	MediaIDs     []string `json:"media_ids"`
	MediaAlts    []string `json:"media_alts"`
	ReplyTo      string   `json:"reply_to"`
	QuoteOf      string   `json:"quote_of"`
	ChannelID    string   `json:"channel_id"`
	Topics       []string `json:"topics"`
	Lang         string   `json:"lang"`
}

func (s *Server) FeedCreatePost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.createFeedPost(w, r, c, "")
}

func (s *Server) FeedCreateComment(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.createFeedPost(w, r, c, r.PathValue("id"))
}

func (s *Server) createFeedPost(w http.ResponseWriter, r *http.Request, c session.Claims, forcedReply string) {
	var req feedCreateRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if forcedReply != "" {
		req.ReplyTo = forcedReply
	}
	ctx := r.Context()

	body := strings.TrimSpace(req.Body)
	if utf8.RuneCountInString(body) > feedMaxBody {
		writeError(w, http.StatusBadRequest, "body_too_long", "post is longer than 4000 characters")
		return
	}
	if req.ClientPostID == "" || len(req.ClientPostID) > 64 {
		writeError(w, http.StatusBadRequest, "invalid_request", "client_post_id is required (1..64 characters)")
		return
	}
	if len(req.MediaIDs) > feedMaxMedia {
		writeError(w, http.StatusBadRequest, "too_many_media", "at most 4 attachments per post")
		return
	}
	if body == "" && len(req.MediaIDs) == 0 {
		writeError(w, http.StatusBadRequest, "empty_post", "a post needs text or media")
		return
	}
	if req.ReplyTo != "" && req.QuoteOf != "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "a post cannot be both a reply and a quote")
		return
	}
	if req.ChannelID != "" && req.ReplyTo != "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "channel posts cannot be replies")
		return
	}

	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	if st.Level == trust.LevelBlocked {
		writeError(w, http.StatusForbidden, "account_blocked", "this account cannot publish")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "feed:post:min", Window: time.Minute, Limit: 30}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		s.trust.RecordViolation(ctx, c.UserID, c.DeviceID, "rate_limited_post")
		writeLimit(w, dec, "too many posts, slow down")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "feed:post:day", Window: 24 * time.Hour, Limit: 300}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "daily post limit reached")
		return
	}

	// A retry with the same client id returns the post that already exists,
	// before any counter is consumed twice.
	var existingID string
	err = s.pool.QueryRow(ctx, `
		SELECT id FROM posts WHERE author_id = $1 AND client_post_id = $2`,
		c.UserID, req.ClientPostID).Scan(&existingID)
	if err == nil {
		post, loadErr := s.loadFeedPost(ctx, c.UserID, existingID)
		if loadErr != nil {
			writeError(w, http.StatusConflict, "duplicate", "this post was already created")
			return
		}
		writeJSON(w, http.StatusOK, post)
		return
	}
	if !isNoRows(err) {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	topics := normalizeTopics(req.Topics)
	lang := strings.ToLower(strings.TrimSpace(req.Lang))
	if !feedLangRe.MatchString(lang) {
		lang = "ru"
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// Reply shape.
	var replyTo, rootID *string
	depth := 0
	var parentAuthor string
	if req.ReplyTo != "" {
		var parentRoot *string
		var parentDepth int
		err := tx.QueryRow(ctx, `
			SELECT p.root_id, p.depth, p.author_id FROM posts p
            WHERE p.id=$1 AND p.deleted_at IS NULL AND NOT EXISTS (
                SELECT 1 FROM posts root JOIN feed_channels c ON c.id=root.channel_id
                WHERE root.id=coalesce(p.root_id,p.id) AND c.is_private
            )`, req.ReplyTo).
			Scan(&parentRoot, &parentDepth, &parentAuthor)
		if err != nil {
			writeError(w, http.StatusNotFound, "not_found", "the post being replied to does not exist")
			return
		}
		depth = parentDepth + 1
		if depth > feedMaxDepth {
			writeError(w, http.StatusBadRequest, "thread_too_deep",
				"this thread is already 3 levels deep; reply to the original post")
			return
		}
		replyTo = &req.ReplyTo
		if parentRoot != nil {
			rootID = parentRoot
		} else {
			rootID = &req.ReplyTo
		}
	}

	// Quote shape.
	var quoteOf *string
	if req.QuoteOf != "" {
		var targetKind string
		err := tx.QueryRow(ctx, `
			SELECT kind FROM posts p WHERE id = $1 AND deleted_at IS NULL
            AND NOT EXISTS(SELECT 1 FROM feed_channels c WHERE c.id=p.channel_id AND c.is_private)`, req.QuoteOf).Scan(&targetKind)
		if err != nil {
			writeError(w, http.StatusNotFound, "not_found", "the quoted post does not exist")
			return
		}
		if targetKind == "reply" {
			writeError(w, http.StatusBadRequest, "invalid_quote", "a reply cannot be quoted")
			return
		}
		quoteOf = &req.QuoteOf
	}

	// Channel permission.
	var channelID *string
	if req.ChannelID != "" {
		var role string
		err := tx.QueryRow(ctx, `
			SELECT role FROM feed_channel_admins
			WHERE channel_id = $1 AND user_id = $2`, req.ChannelID, c.UserID).Scan(&role)
		if err != nil {
			writeError(w, http.StatusForbidden, "channel_forbidden", "you are not an administrator of this channel")
			return
		}
		channelID = &req.ChannelID
	}

	// Media ownership: an id alone must not let a person attach somebody
	// else's upload to their own post.
	kinds := make([]string, 0, len(req.MediaIDs))
	for _, mediaID := range req.MediaIDs {
		var owner, kind string
		err := tx.QueryRow(ctx, `
			SELECT owner_id, kind FROM feed_media WHERE id = $1 AND status = 'ready'`, mediaID).
			Scan(&owner, &kind)
		if err != nil || owner != c.UserID {
			writeError(w, http.StatusBadRequest, "invalid_media", "attachment is unknown or belongs to another account")
			return
		}
		kinds = append(kinds, kind)
	}
	if len(kinds) > 1 {
		for _, kind := range kinds {
			if kind == "video" {
				writeError(w, http.StatusBadRequest, "invalid_media", "a video cannot be mixed with other attachments")
				return
			}
		}
	}

	kind := "post"
	switch {
	case replyTo != nil:
		kind = "reply"
	case quoteOf != nil:
		kind = "quote"
	}

	postID := newULID()
	link := ""
	if match := feedURLRe.FindString(body); match != "" {
		link = match
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO posts (id, author_id, channel_id, kind, body, repost_of, reply_to, root_id,
		                   depth, lang, topics, link_url, client_post_id)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)`,
		postID, c.UserID, channelID, kind, body, quoteOf, replyTo, rootID,
		depth, lang, topics, nullIfEmpty(link), req.ClientPostID); err != nil {
		if uniqueConstraint(err) == "posts_idempotency_idx" {
			writeError(w, http.StatusConflict, "duplicate", "this post was already created")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	for i, mediaID := range req.MediaIDs {
		alt := ""
		if i < len(req.MediaAlts) {
			alt = strings.TrimSpace(req.MediaAlts[i])
			if utf8.RuneCountInString(alt) > 280 {
				alt = string([]rune(alt)[:280])
			}
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO post_media (post_id, position, media_id, alt) VALUES ($1, $2, $3, $4)`,
			postID, i, mediaID, alt); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}

	tags := append([]string{}, topics...)
	for _, match := range feedHashtagRe.FindAllStringSubmatch(body, 8) {
		tag := strings.ToLower(match[1])
		if feedTopicRe.MatchString(tag) {
			tags = append(tags, tag)
		}
	}
	tags = dedupeStrings(tags, 5)
	for _, tag := range tags {
		if _, err := tx.Exec(ctx, `
			INSERT INTO hashtags (tag) VALUES ($1)
			ON CONFLICT (tag) DO UPDATE SET post_count = hashtags.post_count + 1, updated_at = now()`,
			tag); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO post_hashtags (post_id, tag) VALUES ($1, $2)
			ON CONFLICT DO NOTHING`, postID, tag); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}

	if replyTo != nil {
		if _, err := tx.Exec(ctx, `UPDATE posts SET reply_count = reply_count + 1 WHERE id = $1`, *replyTo); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		s.notifyFeed(ctx, tx, parentAuthor, c.UserID, "reply", postID, body)
	}
	if quoteOf != nil {
		if _, err := tx.Exec(ctx, `UPDATE posts SET repost_count = repost_count + 1 WHERE id = $1`, *quoteOf); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		var quotedAuthor string
		_ = tx.QueryRow(ctx, `SELECT author_id FROM posts WHERE id = $1`, *quoteOf).Scan(&quotedAuthor)
		s.notifyFeed(ctx, tx, quotedAuthor, c.UserID, "repost", postID, body)
	}

	for _, match := range feedMentionRe.FindAllStringSubmatch(body, 5) {
		var mentionedID string
		if err := tx.QueryRow(ctx, `
			SELECT id FROM users WHERE lower(username) = lower($1) AND deleted_at IS NULL`,
			match[1]).Scan(&mentionedID); err == nil {
			s.notifyFeed(ctx, tx, mentionedID, c.UserID, "mention", postID, body)
		}
	}

	if _, err := tx.Exec(ctx, `
		INSERT INTO feed_events (kind, actor_id, post_id, payload)
		VALUES ('post.created', $1, $2, jsonb_build_object('kind', $3::text, 'channel', coalesce($4::text, '')))`,
		c.UserID, postID, kind, channelID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	post, err := s.loadFeedPost(ctx, c.UserID, postID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "post")
		return
	}
	writeJSON(w, http.StatusCreated, post)
}

func (s *Server) FeedUpdatePost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Body string `json:"body"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	body := strings.TrimSpace(req.Body)
	if utf8.RuneCountInString(body) > feedMaxBody {
		writeError(w, http.StatusBadRequest, "body_too_long", "post is longer than 4000 characters")
		return
	}
	ctx := r.Context()
	postID := r.PathValue("id")

	var authorID, kind string
	var channelID *string
	err := s.pool.QueryRow(ctx, `
		SELECT author_id, kind, channel_id FROM posts
		WHERE id = $1 AND deleted_at IS NULL`, postID).Scan(&authorID, &kind, &channelID)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "post not found")
		return
	}
	if kind == "repost" {
		writeError(w, http.StatusBadRequest, "invalid_request", "a repost has no text to edit")
		return
	}
	if !s.canEditPost(ctx, c.UserID, authorID, channelID) {
		writeError(w, http.StatusForbidden, "forbidden", "only the author can edit this post")
		return
	}
	if body == "" {
		var media int
		_ = s.pool.QueryRow(ctx, `SELECT count(*) FROM post_media WHERE post_id = $1`, postID).Scan(&media)
		if media == 0 {
			writeError(w, http.StatusBadRequest, "empty_post", "a post needs text or media")
			return
		}
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	link := ""
	if match := feedURLRe.FindString(body); match != "" {
		link = match
	}
	if _, err := tx.Exec(ctx, `
		UPDATE posts SET body = $2, link_url = $3, edited_at = now() WHERE id = $1`,
		postID, body, nullIfEmpty(link)); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	// Hashtags are recomputed, and the old counts are returned first: an edit
	// that drops #tag must not leave it trending forever.
	rows, err := tx.Query(ctx, `SELECT tag FROM post_hashtags WHERE post_id = $1`, postID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	oldTags := []string{}
	for rows.Next() {
		var tag string
		if err := rows.Scan(&tag); err == nil {
			oldTags = append(oldTags, tag)
		}
	}
	rows.Close()
	for _, tag := range oldTags {
		_, _ = tx.Exec(ctx, `UPDATE hashtags SET post_count = greatest(0, post_count - 1) WHERE tag = $1`, tag)
	}
	_, _ = tx.Exec(ctx, `DELETE FROM post_hashtags WHERE post_id = $1`, postID)

	tags := []string{}
	for _, match := range feedHashtagRe.FindAllStringSubmatch(body, 8) {
		tag := strings.ToLower(match[1])
		if feedTopicRe.MatchString(tag) {
			tags = append(tags, tag)
		}
	}
	for _, tag := range dedupeStrings(tags, 5) {
		_, _ = tx.Exec(ctx, `INSERT INTO hashtags (tag) VALUES ($1)
			ON CONFLICT (tag) DO UPDATE SET post_count = hashtags.post_count + 1, updated_at = now()`, tag)
		_, _ = tx.Exec(ctx, `INSERT INTO post_hashtags (post_id, tag) VALUES ($1, $2)
			ON CONFLICT DO NOTHING`, postID, tag)
	}

	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	post, err := s.loadFeedPost(ctx, c.UserID, postID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "post")
		return
	}
	writeJSON(w, http.StatusOK, post)
}

func (s *Server) FeedDeletePost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	postID := r.PathValue("id")

	var authorID, kind string
	var channelID, replyTo, repostOf *string
	err := s.pool.QueryRow(ctx, `
		SELECT author_id, kind, channel_id, reply_to, repost_of FROM posts
		WHERE id = $1 AND deleted_at IS NULL`, postID).
		Scan(&authorID, &kind, &channelID, &replyTo, &repostOf)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "post not found")
		return
	}
	if !s.canEditPost(ctx, c.UserID, authorID, channelID) {
		writeError(w, http.StatusForbidden, "forbidden", "only the author can delete this post")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		UPDATE posts SET deleted_at = now(),
		       client_post_id = CASE WHEN kind = 'repost' THEN NULL ELSE client_post_id END
		WHERE id = $1`, postID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if replyTo != nil {
		_, _ = tx.Exec(ctx, `UPDATE posts SET reply_count = greatest(0, reply_count - 1) WHERE id = $1`, *replyTo)
	}
	if repostOf != nil {
		_, _ = tx.Exec(ctx, `UPDATE posts SET repost_count = greatest(0, repost_count - 1) WHERE id = $1`, *repostOf)
	}
	rows, err := tx.Query(ctx, `SELECT tag FROM post_hashtags WHERE post_id = $1`, postID)
	if err == nil {
		tags := []string{}
		for rows.Next() {
			var tag string
			if err := rows.Scan(&tag); err == nil {
				tags = append(tags, tag)
			}
		}
		rows.Close()
		for _, tag := range tags {
			_, _ = tx.Exec(ctx, `UPDATE hashtags SET post_count = greatest(0, post_count - 1) WHERE tag = $1`, tag)
		}
	}
	_, _ = tx.Exec(ctx, `DELETE FROM post_hashtags WHERE post_id = $1`, postID)

	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) canEditPost(ctx context.Context, userID, authorID string, channelID *string) bool {
	if userID == authorID {
		return true
	}
	if channelID == nil {
		return false
	}
	var exists bool
	_ = s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM feed_channel_admins
		WHERE channel_id = $1 AND user_id = $2 AND role IN ('owner', 'admin'))`,
		*channelID, userID).Scan(&exists)
	return exists
}

// --- reactions -------------------------------------------------------------

func (s *Server) FeedLike(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedLike(w, r, c, true)
}

func (s *Server) FeedUnlike(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedLike(w, r, c, false)
}

func (s *Server) feedLike(w http.ResponseWriter, r *http.Request, c session.Claims, add bool) {
	ctx := r.Context()
	postID := r.PathValue("id")

	var authorID string
	err := s.pool.QueryRow(ctx, `
		SELECT author_id FROM posts WHERE id = $1 AND deleted_at IS NULL`, postID).Scan(&authorID)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "post not found")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "feed:like:min", Window: time.Minute, Limit: 240}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many reactions, slow down")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	changed := false
	if add {
		tag, err := tx.Exec(ctx, `
			INSERT INTO post_likes (post_id, user_id) VALUES ($1, $2)
			ON CONFLICT DO NOTHING`, postID, c.UserID)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		changed = tag.RowsAffected() == 1
		if changed {
			_, _ = tx.Exec(ctx, `UPDATE posts SET like_count = like_count + 1 WHERE id = $1`, postID)
			s.notifyFeed(ctx, tx, authorID, c.UserID, "like", postID, "")
		}
	} else {
		tag, err := tx.Exec(ctx, `DELETE FROM post_likes WHERE post_id = $1 AND user_id = $2`, postID, c.UserID)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		changed = tag.RowsAffected() == 1
		if changed {
			_, _ = tx.Exec(ctx, `UPDATE posts SET like_count = greatest(0, like_count - 1) WHERE id = $1`, postID)
		}
	}

	var count int
	_ = tx.QueryRow(ctx, `SELECT like_count FROM posts WHERE id = $1`, postID).Scan(&count)
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"liked": add, "like_count": count, "changed": changed})
}

func (s *Server) FeedBookmark(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedBookmark(w, r, c, true)
}

func (s *Server) FeedUnbookmark(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedBookmark(w, r, c, false)
}

func (s *Server) feedBookmark(w http.ResponseWriter, r *http.Request, c session.Claims, add bool) {
	ctx := r.Context()
	postID := r.PathValue("id")
	var exists bool
	if err := s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM posts WHERE id = $1 AND deleted_at IS NULL)`, postID).Scan(&exists); err != nil || !exists {
		writeError(w, http.StatusNotFound, "not_found", "post not found")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	changed := false
	if add {
		tag, err := tx.Exec(ctx, `
			INSERT INTO post_bookmarks (post_id, user_id) VALUES ($1, $2)
			ON CONFLICT DO NOTHING`, postID, c.UserID)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		changed = tag.RowsAffected() == 1
		if changed {
			_, _ = tx.Exec(ctx, `UPDATE posts SET bookmark_count = bookmark_count + 1 WHERE id = $1`, postID)
		}
	} else {
		tag, err := tx.Exec(ctx, `DELETE FROM post_bookmarks WHERE post_id = $1 AND user_id = $2`, postID, c.UserID)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		changed = tag.RowsAffected() == 1
		if changed {
			_, _ = tx.Exec(ctx, `UPDATE posts SET bookmark_count = greatest(0, bookmark_count - 1) WHERE id = $1`, postID)
		}
	}
	var count int
	_ = tx.QueryRow(ctx, `SELECT bookmark_count FROM posts WHERE id = $1`, postID).Scan(&count)
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"bookmarked": add, "bookmark_count": count, "changed": changed})
}

func (s *Server) FeedRepost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	postID := r.PathValue("id")

	var authorID, kind string
	err := s.pool.QueryRow(ctx, `
		SELECT author_id, kind FROM posts WHERE id = $1 AND deleted_at IS NULL`, postID).
		Scan(&authorID, &kind)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "post not found")
		return
	}
	if kind == "reply" {
		writeError(w, http.StatusBadRequest, "invalid_repost", "a reply cannot be reposted")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	repostID := newULID()
	tag, err := tx.Exec(ctx, `
		INSERT INTO posts (id, author_id, kind, body, repost_of, client_post_id)
		VALUES ($1, $2, 'repost', '', $3, $4)
		ON CONFLICT (author_id, repost_of) WHERE kind = 'repost' AND deleted_at IS NULL DO NOTHING`,
		repostID, c.UserID, postID, "repost:"+postID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	changed := tag.RowsAffected() == 1
	if changed {
		_, _ = tx.Exec(ctx, `UPDATE posts SET repost_count = repost_count + 1 WHERE id = $1`, postID)
		s.notifyFeed(ctx, tx, authorID, c.UserID, "repost", postID, "")
		_, _ = tx.Exec(ctx, `INSERT INTO feed_events (kind, actor_id, post_id) VALUES ('post.reposted', $1, $2)`,
			c.UserID, postID)
	}
	var count int
	_ = tx.QueryRow(ctx, `SELECT repost_count FROM posts WHERE id = $1`, postID).Scan(&count)
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"reposted": true, "repost_count": count, "changed": changed})
}

func (s *Server) FeedUnrepost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	postID := r.PathValue("id")

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// client_post_id is cleared with the soft delete: otherwise the idempotency
	// index would reject a legitimate re-repost of the same post later.
	tag, err := tx.Exec(ctx, `
		UPDATE posts SET deleted_at = now(), client_post_id = NULL
		WHERE author_id = $1 AND repost_of = $2 AND kind = 'repost' AND deleted_at IS NULL`,
		c.UserID, postID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	changed := tag.RowsAffected() > 0
	if changed {
		_, _ = tx.Exec(ctx, `UPDATE posts SET repost_count = greatest(0, repost_count - 1) WHERE id = $1`, postID)
	}
	var count int
	_ = tx.QueryRow(ctx, `SELECT repost_count FROM posts WHERE id = $1`, postID).Scan(&count)
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"reposted": false, "repost_count": count, "changed": changed})
}

// --- social graph ----------------------------------------------------------

func (s *Server) FeedFollowUser(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	target := r.PathValue("id")
	if target == c.UserID {
		writeError(w, http.StatusBadRequest, "invalid_target", "you cannot follow yourself")
		return
	}
	var exists bool
	if err := s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM users WHERE id = $1 AND deleted_at IS NULL)`, target).Scan(&exists); err != nil || !exists {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "feed:follow:hour", Window: time.Hour, Limit: 60}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many follows, slow down")
		return
	}
	var blocked bool
	_ = s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM blocks
		WHERE (owner_id = $1 AND user_id = $2) OR (owner_id = $2 AND user_id = $1))`,
		c.UserID, target).Scan(&blocked)
	if blocked {
		writeError(w, http.StatusForbidden, "blocked", "this account is blocked")
		return
	}
	tag, err := s.pool.Exec(ctx, `
		INSERT INTO feed_follows (follower_id, target_type, target_id) VALUES ($1, 'user', $2)
		ON CONFLICT DO NOTHING`, c.UserID, target)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 1 {
		tx, err := s.pool.Begin(ctx)
		if err == nil {
			s.notifyFeed(ctx, tx, target, c.UserID, "follow", "", "")
			_ = tx.Commit(ctx)
		}
	}
	var followers int
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM feed_follows WHERE target_type = 'user' AND target_id = $1`, target).Scan(&followers)
	writeJSON(w, http.StatusOK, map[string]any{"following": true, "followers": followers})
}

func (s *Server) FeedUnfollowUser(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	target := r.PathValue("id")
	if _, err := s.pool.Exec(ctx, `
		DELETE FROM feed_follows WHERE follower_id = $1 AND target_type = 'user' AND target_id = $2`,
		c.UserID, target); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var followers int
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM feed_follows WHERE target_type = 'user' AND target_id = $1`, target).Scan(&followers)
	writeJSON(w, http.StatusOK, map[string]any{"following": false, "followers": followers})
}

func (s *Server) FeedFollowChannel(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	channelID := r.PathValue("id")
	var private bool
	err := s.pool.QueryRow(ctx, `SELECT is_private FROM feed_channels WHERE id = $1`, channelID).Scan(&private)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "channel not found")
		return
	}
	if private {
		writeError(w, http.StatusForbidden, "private_channel", "this channel is invite-only")
		return
	}
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO feed_follows (follower_id, target_type, target_id) VALUES ($1, 'channel', $2)
		ON CONFLICT DO NOTHING`, c.UserID, channelID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var followers int
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM feed_follows WHERE target_type = 'channel' AND target_id = $1`, channelID).Scan(&followers)
	writeJSON(w, http.StatusOK, map[string]any{"following": true, "followers": followers})
}

func (s *Server) FeedUnfollowChannel(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	channelID := r.PathValue("id")
	if _, err := s.pool.Exec(ctx, `
		DELETE FROM feed_follows WHERE follower_id = $1 AND target_type = 'channel' AND target_id = $2`,
		c.UserID, channelID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var followers int
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM feed_follows WHERE target_type = 'channel' AND target_id = $1`, channelID).Scan(&followers)
	writeJSON(w, http.StatusOK, map[string]any{"following": false, "followers": followers})
}

// --- preferences and feedback ---------------------------------------------

func (s *Server) FeedPutPreferences(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Interests       []string `json:"interests"`
		Languages       []string `json:"languages"`
		Recommendations *bool    `json:"recommendations"`
		Autoplay        string   `json:"autoplay"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	interests := []string{}
	for _, raw := range req.Interests {
		value := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(raw, "#")))
		if feedTopicRe.MatchString(value) && !containsString(interests, value) {
			interests = append(interests, value)
		}
		if len(interests) == 20 {
			break
		}
	}
	languages := []string{}
	for _, raw := range req.Languages {
		value := strings.ToLower(strings.TrimSpace(raw))
		if feedLangRe.MatchString(value) && !containsString(languages, value) {
			languages = append(languages, value)
		}
	}
	if len(languages) == 0 {
		languages = []string{"ru"}
	}
	recommendations := true
	if req.Recommendations != nil {
		recommendations = *req.Recommendations
	}
	autoplay := req.Autoplay
	if autoplay != "never" && autoplay != "wifi" && autoplay != "always" {
		autoplay = "wifi"
	}

	if _, err := s.pool.Exec(r.Context(), `
		INSERT INTO feed_preferences (user_id, interests, languages, recommendations, autoplay, updated_at)
		VALUES ($1, $2, $3, $4, $5, now())
		ON CONFLICT (user_id) DO UPDATE SET
			interests = EXCLUDED.interests,
			languages = EXCLUDED.languages,
			recommendations = EXCLUDED.recommendations,
			autoplay = EXCLUDED.autoplay,
			updated_at = now()`,
		c.UserID, interests, languages, recommendations, autoplay); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, feedPreferences{
		Interests: interests, Languages: languages,
		Recommendations: recommendations, Autoplay: autoplay,
	})
}

func (s *Server) FeedFeedback(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		TargetType string `json:"target_type"`
		TargetID   string `json:"target_id"`
		Kind       string `json:"kind"`
		Note       string `json:"note"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	validTarget := map[string]bool{"post": true, "author": true, "channel": true, "topic": true}
	validKind := map[string]bool{"not_interested": true, "less": true, "more": true, "mute": true, "report": true}
	if !validTarget[req.TargetType] || !validKind[req.Kind] || req.TargetID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "unknown feedback target or kind")
		return
	}
	ctx := r.Context()
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "feed:feedback:hour", Window: time.Hour, Limit: 120}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many feedback actions, slow down")
		return
	}

	// The target must exist. Otherwise a typo silently mutes nothing and the
	// person believes the feed changed.
	var exists bool
	switch req.TargetType {
	case "post":
		_ = s.pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM posts WHERE id = $1 AND deleted_at IS NULL)`, req.TargetID).Scan(&exists)
	case "author":
		_ = s.pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM users WHERE id = $1 AND deleted_at IS NULL)`, req.TargetID).Scan(&exists)
	case "channel":
		_ = s.pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM feed_channels WHERE id = $1)`, req.TargetID).Scan(&exists)
	case "topic":
		exists = feedTopicRe.MatchString(strings.ToLower(req.TargetID))
	}
	if !exists {
		writeError(w, http.StatusNotFound, "not_found", "feedback target not found")
		return
	}

	if _, err := s.pool.Exec(ctx, `
		INSERT INTO feed_feedback (user_id, target_type, target_id, kind)
		VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING`,
		c.UserID, req.TargetType, req.TargetID, req.Kind); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	if req.Kind == "report" && req.TargetType == "post" {
		var authorID string
		_ = s.pool.QueryRow(ctx, `SELECT author_id FROM posts WHERE id = $1`, req.TargetID).Scan(&authorID)
		note := strings.TrimSpace(req.Note)
		if note == "" {
			note = "post " + req.TargetID
		} else {
			note = "post " + req.TargetID + ": " + note
		}
		if len([]rune(note)) > 1000 {
			note = string([]rune(note)[:1000])
		}
		_, _ = s.pool.Exec(ctx, `
			INSERT INTO reports (id, reporter_id, target_user_id, category, note)
			VALUES ($1, $2, $3, 'other', $4)`,
			newULID(), c.UserID, authorID, note)
	}
	w.WriteHeader(http.StatusNoContent)
}

// --- channels --------------------------------------------------------------

func (s *Server) FeedCreateChannel(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Handle      string `json:"handle"`
		Title       string `json:"title"`
		Description string `json:"description"`
		Private     bool   `json:"private"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	handle := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(req.Handle, "@")))
	title := strings.TrimSpace(req.Title)
	description := strings.TrimSpace(req.Description)
	if !feedHandleRe.MatchString(handle) {
		writeError(w, http.StatusBadRequest, "invalid_handle", "handle must be 3..32 characters: a-z, 0-9, _")
		return
	}
	if title == "" || utf8.RuneCountInString(title) > 64 {
		writeError(w, http.StatusBadRequest, "invalid_title", "title must be 1..64 characters")
		return
	}
	if utf8.RuneCountInString(description) > 512 {
		writeError(w, http.StatusBadRequest, "invalid_description", "description is longer than 512 characters")
		return
	}
	ctx := r.Context()
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "feed:channel:day", Window: 24 * time.Hour, Limit: 3}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many channels created today")
		return
	}
	var reserved bool
	if err := s.pool.QueryRow(ctx, `SELECT nexus_reserved_username($1)`, handle).Scan(&reserved); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if reserved {
		writeError(w, http.StatusConflict, "handle_reserved", "this handle is reserved")
		return
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	channelID := newULID()
	if _, err := tx.Exec(ctx, `
		INSERT INTO feed_channels (id, owner_id, handle, title, description, is_private)
		VALUES ($1, $2, $3, $4, $5, $6)`,
		channelID, c.UserID, handle, title, description, req.Private); err != nil {
		if uniqueConstraint(err) == "feed_channels_handle_idx" {
			writeError(w, http.StatusConflict, "handle_taken", "this handle is already taken")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO feed_channel_admins (channel_id, user_id, role) VALUES ($1, $2, 'owner')`,
		channelID, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	s.writeChannelProfile(w, r, c, channelID, http.StatusCreated)
}

func (s *Server) FeedChannel(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.writeChannelProfile(w, r, c, r.PathValue("id"), http.StatusOK)
}

func (s *Server) writeChannelProfile(w http.ResponseWriter, r *http.Request, c session.Claims, idOrHandle string, status int) {
	ctx := r.Context()
	var (
		id, handle, title, description string
		ownerID                        string
		private                        bool
		createdAt                      time.Time
		avatar, banner                 *string
	)
	err := s.pool.QueryRow(ctx, `
		SELECT id, owner_id, handle, title, description, avatar_media_id, banner_media_id, is_private, created_at
		FROM feed_channels WHERE id = $1 OR lower(handle) = lower($1)`, idOrHandle).
		Scan(&id, &ownerID, &handle, &title, &description, &avatar, &banner, &private, &createdAt)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "channel not found")
		return
	}
	var followers, posts int
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM feed_follows WHERE target_type = 'channel' AND target_id = $1`, id).Scan(&followers)
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM posts WHERE channel_id = $1 AND deleted_at IS NULL AND kind <> 'reply'`, id).Scan(&posts)
	var following, isAdmin, verified bool
	_ = s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM feed_follows
		WHERE follower_id = $1 AND target_type = 'channel' AND target_id = $2)`, c.UserID, id).Scan(&following)
	_ = s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM feed_channel_admins WHERE channel_id = $1 AND user_id = $2)`,
		id, c.UserID).Scan(&isAdmin)
	_ = s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM feed_verifications
		WHERE subject_type = 'channel' AND subject_id = $1 AND revoked_at IS NULL)`, id).Scan(&verified)

	if private && !following && !isAdmin && ownerID != c.UserID {
		writeError(w, 404, "not_found", "channel not found")
		return
	}
	profile := map[string]any{
		"id": id, "handle": handle, "title": title, "description": description,
		"private": private, "verified": verified, "followers": followers, "posts": posts,
		"is_following": following, "is_admin": isAdmin, "is_owner": ownerID == c.UserID,
		"created_at": createdAt.UTC().Format(time.RFC3339),
	}
	if avatar != nil {
		profile["avatar_url"] = "/v1/feed/media/" + *avatar
	}
	if banner != nil {
		profile["banner_url"] = "/v1/feed/media/" + *banner
	}
	writeJSON(w, status, profile)
}

func (s *Server) FeedChannelPosts(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	id := r.PathValue("id")
	limit := clampFeedLimit(atoiDefault(r.URL.Query().Get("limit"), feedPageDefault))
	before := r.URL.Query().Get("before")
	where := `p.channel_id = $2 AND ` + feedChannelVisible
	args := []any{id}
	if before != "" {
		ts, err := time.Parse(time.RFC3339, before)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_cursor", "before must be RFC3339")
			return
		}
		where += ` AND p.created_at < $3`
		args = append(args, ts)
	}
	posts, err := s.feedPosts(ctx, c.UserID, where, args, "p.created_at DESC", limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "channel posts")
		return
	}
	next := ""
	if len(posts) == limit {
		next = posts[len(posts)-1].CreatedAt
	}
	writeJSON(w, http.StatusOK, map[string]any{"posts": posts, "next_before": next})
}

func (s *Server) FeedUpdateChannel(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req struct {
		Title       *string `json:"title"`
		Description *string `json:"description"`
		Private     *bool   `json:"private"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ctx := r.Context()
	channelID := r.PathValue("id")
	if req.Title != nil {
		title := strings.TrimSpace(*req.Title)
		if title == "" || utf8.RuneCountInString(title) > 64 {
			writeError(w, http.StatusBadRequest, "invalid_title", "title must be 1..64 characters")
			return
		}
		req.Title = &title
	}
	if req.Description != nil {
		description := strings.TrimSpace(*req.Description)
		if utf8.RuneCountInString(description) > 512 {
			writeError(w, http.StatusBadRequest, "invalid_description", "description is longer than 512 characters")
			return
		}
		req.Description = &description
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	tag, err := tx.Exec(ctx, `UPDATE feed_channels f SET title=coalesce($3,title),description=coalesce($4,description),
 is_private=coalesce($5,is_private),updated_at=now()
 WHERE f.id=$1 AND EXISTS(SELECT 1 FROM feed_channel_admins a WHERE a.channel_id=f.id AND a.user_id=$2 AND a.role IN ('owner','admin'))`, channelID, c.UserID, req.Title, req.Description, req.Private)
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	if tag.RowsAffected() != 1 {
		writeError(w, 403, "channel_forbidden", "only channel administrators can edit it")
		return
	}
	if req.Private != nil && !*req.Private {
		_, err = tx.Exec(ctx, `DELETE FROM feed_channel_invites WHERE channel_id=$1`, channelID)
	}
	if err != nil || tx.Commit(ctx) != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	s.writeChannelProfile(w, r, c, channelID, http.StatusOK)
}

// --- helpers ---------------------------------------------------------------

func (s *Server) notifyFeed(ctx context.Context, tx pgx.Tx, recipient, actor, kind, postID, body string) {
	if recipient == "" || recipient == actor {
		return
	}
	var blocked bool
	if err := tx.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM blocks
		WHERE (owner_id = $1 AND user_id = $2) OR (owner_id = $2 AND user_id = $1))`,
		recipient, actor).Scan(&blocked); err != nil || blocked {
		return
	}
	preview := body
	if utf8.RuneCountInString(preview) > 140 {
		preview = string([]rune(preview)[:140])
	}
	_, _ = tx.Exec(ctx, `
		INSERT INTO feed_notifications (id, user_id, actor_id, kind, post_id, body)
		VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT DO NOTHING`,
		newULID(), recipient, actor, kind, nullIfEmpty(postID), preview)
}

func normalizeTopics(raw []string) []string {
	out := []string{}
	for _, value := range raw {
		topic := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(value, "#")))
		if feedTopicRe.MatchString(topic) && !containsString(out, topic) {
			out = append(out, topic)
		}
		if len(out) == feedMaxTopics {
			break
		}
	}
	return out
}

func dedupeStrings(values []string, limit int) []string {
	out := []string{}
	for _, value := range values {
		if value == "" || containsString(out, value) {
			continue
		}
		out = append(out, value)
		if len(out) == limit {
			break
		}
	}
	return out
}

func containsString(values []string, needle string) bool {
	for _, value := range values {
		if value == needle {
			return true
		}
	}
	return false
}

// feedJSON is used by tests and the media handler to keep payload shapes in
// one place instead of ad-hoc maps.
func feedJSON(v any) ([]byte, error) { return json.Marshal(v) }
