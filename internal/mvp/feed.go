package mvp

import (
	"context"
	"encoding/base64"
	"fmt"
	"math"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/session"
)

// NEXUS FEED is a public surface. Everything in this file deals with content
// the server is allowed to read: posts, channels, follow graph and ranking
// signals. Private MLS messages never enter these tables and never will.

const (
	feedMaxBody        = 4000
	feedMaxMedia       = 4
	feedMaxTopics      = 3
	feedPageDefault    = 20
	feedPageMax        = 50
	feedCandidateLimit = 300
	feedWindow         = 14 * 24 * time.Hour
	feedMaxDepth       = 3
)

// A private channel is visible to its administrators and followers only.
// Without this clause a private channel's posts would leak into For You and
// search simply because the ranking query does not know about channel privacy.
const feedChannelVisible = `(p.channel_id IS NULL OR NOT EXISTS (
	SELECT 1 FROM feed_channels vc WHERE vc.id = p.channel_id AND vc.is_private
) OR EXISTS (
	SELECT 1 FROM feed_channel_admins va
	WHERE va.channel_id = p.channel_id AND va.user_id = $1
) OR EXISTS (
	SELECT 1 FROM feed_follows vf
	WHERE vf.follower_id = $1 AND vf.target_type = 'channel' AND vf.target_id = p.channel_id
))`

type feedAuthor struct {
	ID          string `json:"id"`
	Username    string `json:"username"`
	DisplayName string `json:"display_name"`
	Verified    bool   `json:"verified"`
	AvatarURL   string `json:"avatar_url,omitempty"`
	BannerURL   string `json:"banner_url,omitempty"`
}

type feedChannel struct {
	ID          string `json:"id"`
	Handle      string `json:"handle"`
	Title       string `json:"title"`
	Description string `json:"description,omitempty"`
	AvatarURL   string `json:"avatar_url,omitempty"`
	Verified    bool   `json:"verified"`
	Private     bool   `json:"private"`
}

type feedMedia struct {
	ID         string `json:"id"`
	Kind       string `json:"kind"`
	URL        string `json:"url"`
	Width      int    `json:"width,omitempty"`
	Height     int    `json:"height,omitempty"`
	DurationMS int    `json:"duration_ms,omitempty"`
	Alt        string `json:"alt,omitempty"`
}

type feedPost struct {
	ID            string       `json:"id"`
	Kind          string       `json:"kind"`
	Body          string       `json:"body"`
	Author        feedAuthor   `json:"author"`
	Channel       *feedChannel `json:"channel,omitempty"`
	Media         []feedMedia  `json:"media"`
	Topics        []string     `json:"topics,omitempty"`
	LinkURL       string       `json:"link_url,omitempty"`
	CreatedAt     string       `json:"created_at"`
	EditedAt      string       `json:"edited_at,omitempty"`
	LikeCount     int          `json:"like_count"`
	ReplyCount    int          `json:"reply_count"`
	RepostCount   int          `json:"repost_count"`
	BookmarkCount int          `json:"bookmark_count"`
	Liked         bool         `json:"liked"`
	Bookmarked    bool         `json:"bookmarked"`
	Reposted      bool         `json:"reposted"`
	Pinned        bool         `json:"pinned"`
	ReplyTo       string       `json:"reply_to,omitempty"`
	RootID        string       `json:"root_id,omitempty"`
	Depth         int          `json:"depth"`
	RepostOf      *feedPost    `json:"repost_of,omitempty"`
	Reason        string       `json:"reason,omitempty"`

	// Set while scanning, consumed after the quoted posts are loaded in one
	// extra query. Unexported on purpose: it is a join key, not part of the API.
	repostOfID string
}

type feedPage struct {
	Posts      []feedPost `json:"posts"`
	NextCursor string     `json:"next_cursor,omitempty"`
	HasMore    bool       `json:"has_more"`
	Mode       string     `json:"mode,omitempty"`
	Sort       string     `json:"sort,omitempty"`
}

type feedPreferences struct {
	Interests       []string `json:"interests"`
	Languages       []string `json:"languages"`
	Recommendations bool     `json:"recommendations"`
	Autoplay        string   `json:"autoplay"`
}

type feedViewer struct {
	ID              string
	Interests       []string
	Languages       []string
	Recommendations bool
	Autoplay        string
	FollowedUsers   map[string]bool
	FollowedChans   map[string]bool
	MutedAuthors    map[string]bool
	MutedChannels   map[string]bool
	MutedPosts      map[string]bool
	MutedTopics     map[string]bool
	Blocked         map[string]bool
}

func (s *Server) loadViewer(ctx context.Context, userID string) (*feedViewer, error) {
	v := &feedViewer{
		ID:              userID,
		Languages:       []string{"ru"},
		Recommendations: true,
		Autoplay:        "wifi",
		FollowedUsers:   map[string]bool{},
		FollowedChans:   map[string]bool{},
		MutedAuthors:    map[string]bool{},
		MutedChannels:   map[string]bool{},
		MutedPosts:      map[string]bool{},
		MutedTopics:     map[string]bool{},
		Blocked:         map[string]bool{},
	}

	var interests, languages []string
	var recommendations bool
	var autoplay string
	err := s.pool.QueryRow(ctx, `
		SELECT interests, languages, recommendations, autoplay
		FROM feed_preferences WHERE user_id = $1`, userID).
		Scan(&interests, &languages, &recommendations, &autoplay)
	if err == nil {
		if interests == nil {
			interests = []string{}
		}
		if languages == nil {
			languages = []string{"ru"}
		}
		v.Interests = interests
		v.Languages = languages
		v.Recommendations = recommendations
		v.Autoplay = autoplay
	} else if !isNoRows(err) {
		return nil, err
	}

	rows, err := s.pool.Query(ctx, `
		SELECT target_type, target_id FROM feed_follows WHERE follower_id = $1`, userID)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var kind, id string
		if err := rows.Scan(&kind, &id); err != nil {
			rows.Close()
			return nil, err
		}
		if kind == "user" {
			v.FollowedUsers[id] = true
		} else {
			v.FollowedChans[id] = true
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}

	rows, err = s.pool.Query(ctx, `
		SELECT target_type, target_id, kind FROM feed_feedback WHERE user_id = $1`, userID)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var targetType, targetID, kind string
		if err := rows.Scan(&targetType, &targetID, &kind); err != nil {
			rows.Close()
			return nil, err
		}
		if kind == "more" {
			continue
		}
		switch targetType {
		case "author":
			v.MutedAuthors[targetID] = true
		case "channel":
			v.MutedChannels[targetID] = true
		case "post":
			v.MutedPosts[targetID] = true
		case "topic":
			v.MutedTopics[strings.ToLower(targetID)] = true
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}

	rows, err = s.pool.Query(ctx, `
		SELECT owner_id, user_id FROM blocks
		WHERE owner_id = $1 OR user_id = $1`, userID)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var owner, other string
		if err := rows.Scan(&owner, &other); err != nil {
			rows.Close()
			return nil, err
		}
		if owner == userID {
			v.Blocked[other] = true
		} else {
			v.Blocked[owner] = true
		}
	}
	rows.Close()
	return v, rows.Err()
}

// feedPosts runs one shaped query and attaches media and quoted posts.
// `where` and `order` are compile-time constants from callers; only values are
// passed as parameters.
func (s *Server) feedPosts(ctx context.Context, viewer, where string, args []any,
	order string, limit int) ([]feedPost, error) {
	return s.feedPostsDepth(ctx, viewer, where, args, order, limit, 0)
}

// feedPostsDepth is feedPosts with a quote-recursion budget. Quoted posts are
// loaded by calling back into this function, so without the budget two posts
// that quote each other would recurse until the stack died — one request, no
// authentication needed beyond a normal account. The wire type only carries one
// level of quote anyway, so depth 1 is where hydration stops.
func (s *Server) feedPostsDepth(ctx context.Context, viewer, where string, args []any,
	order string, limit, depth int) ([]feedPost, error) {
	params := append([]any{viewer}, args...)
	limitPos := len(params) + 1

	query := fmt.Sprintf(`
		SELECT p.id, p.kind, p.body, p.created_at, p.edited_at,
		       p.like_count, p.reply_count, p.repost_count, p.bookmark_count,
		       p.pinned, p.reply_to, p.root_id, p.depth, p.repost_of, p.topics, p.link_url,
		       u.id, u.username, u.display_name,
		       (u.verified OR EXISTS (
		           SELECT 1 FROM feed_verifications v
		           WHERE v.subject_type = 'user' AND v.subject_id = u.id AND v.revoked_at IS NULL)),
		       u.banner_media_id, u.avatar_media_id,
		       c.id, c.handle, c.title, c.description, c.avatar_media_id, c.is_private,
		       (c.id IS NOT NULL AND EXISTS (
		           SELECT 1 FROM feed_verifications v
		           WHERE v.subject_type = 'channel' AND v.subject_id = c.id AND v.revoked_at IS NULL)),
		       EXISTS (SELECT 1 FROM post_likes l WHERE l.post_id = p.id AND l.user_id = $1),
		       EXISTS (SELECT 1 FROM post_bookmarks b WHERE b.post_id = p.id AND b.user_id = $1),
		       EXISTS (SELECT 1 FROM posts r WHERE r.author_id = $1 AND r.kind = 'repost'
		               AND r.repost_of = p.id AND r.deleted_at IS NULL)
		FROM posts p
		JOIN users u ON u.id = p.author_id
		LEFT JOIN feed_channels c ON c.id = p.channel_id
		WHERE p.deleted_at IS NULL AND (%s)
		ORDER BY %s
		LIMIT $%d`, where, order, limitPos)

	params = append(params, limit)
	rows, err := s.pool.Query(ctx, query, params...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var posts []feedPost
	var quoteIDs []string
	for rows.Next() {
		var (
			p                                         feedPost
			createdAt                                 time.Time
			editedAt                                  *time.Time
			replyTo, rootID, repostOf, linkURL        *string
			username, banner, chID, chHandle, chTitle *string
			chDescription, chAvatar, authorAvatar     *string
			chPrivate                                 *bool
			authorVerified, channelVerified           bool
			liked, bookmarked, reposted               bool
			topics                                    []string
			displayName                               string
			authorID                                  string
			kind, body                                string
		)
		if err := rows.Scan(
			&p.ID, &kind, &body, &createdAt, &editedAt,
			&p.LikeCount, &p.ReplyCount, &p.RepostCount, &p.BookmarkCount,
			&p.Pinned, &replyTo, &rootID, &p.Depth, &repostOf, &topics, &linkURL,
			&authorID, &username, &displayName, &authorVerified, &banner, &authorAvatar,
			&chID, &chHandle, &chTitle, &chDescription, &chAvatar, &chPrivate,
			&channelVerified, &liked, &bookmarked, &reposted,
		); err != nil {
			return nil, err
		}
		p.Kind = kind
		p.Body = body
		p.CreatedAt = createdAt.UTC().Format(time.RFC3339)
		if editedAt != nil {
			p.EditedAt = editedAt.UTC().Format(time.RFC3339)
		}
		if replyTo != nil {
			p.ReplyTo = *replyTo
		}
		if rootID != nil {
			p.RootID = *rootID
		}
		if linkURL != nil {
			p.LinkURL = *linkURL
		}
		p.Topics = topics
		if p.Topics == nil {
			p.Topics = []string{}
		}
		p.Liked, p.Bookmarked, p.Reposted = liked, bookmarked, reposted
		p.Author = feedAuthor{ID: authorID, DisplayName: displayName, Verified: authorVerified}
		if username != nil {
			p.Author.Username = *username
		}
		if banner != nil {
			p.Author.BannerURL = "/v1/feed/media/" + *banner
		}
		if authorAvatar != nil {
			p.Author.AvatarURL = "/v1/feed/media/" + *authorAvatar
		}
		if chID != nil {
			ch := &feedChannel{ID: *chID, Verified: channelVerified}
			if chHandle != nil {
				ch.Handle = *chHandle
			}
			if chTitle != nil {
				ch.Title = *chTitle
			}
			if chDescription != nil {
				ch.Description = *chDescription
			}
			if chAvatar != nil {
				ch.AvatarURL = "/v1/feed/media/" + *chAvatar
			}
			if chPrivate != nil {
				ch.Private = *chPrivate
			}
			p.Channel = ch
		}
		if repostOf != nil {
			p.repostOfID = *repostOf
			quoteIDs = append(quoteIDs, *repostOf)
		}
		p.Media = []feedMedia{}
		posts = append(posts, p)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if len(posts) == 0 {
		return []feedPost{}, nil
	}

	ids := make([]string, 0, len(posts))
	for i := range posts {
		ids = append(ids, posts[i].ID)
	}
	if err := s.attachFeedMedia(ctx, posts, ids); err != nil {
		return nil, err
	}
	if len(quoteIDs) > 0 && depth == 0 {
		quoted, err := s.feedPostsDepth(ctx, viewer, "p.id = ANY($2)", []any{quoteIDs}, "p.created_at DESC", len(quoteIDs), depth+1)
		if err != nil {
			return nil, err
		}
		byID := make(map[string]feedPost, len(quoted))
		for _, q := range quoted {
			byID[q.ID] = q
		}
		for i := range posts {
			if posts[i].repostOfID == "" {
				continue
			}
			if q, ok := byID[posts[i].repostOfID]; ok {
				copy := q
				posts[i].RepostOf = &copy
			}
		}
	}
	return posts, nil
}

func (s *Server) attachFeedMedia(ctx context.Context, posts []feedPost, ids []string) error {
	rows, err := s.pool.Query(ctx, `
		SELECT pm.post_id, pm.position, pm.alt, m.id, m.kind, m.width, m.height, m.duration_ms
		FROM post_media pm
		JOIN feed_media m ON m.id = pm.media_id
		WHERE pm.post_id = ANY($1) AND m.status = 'ready'
		ORDER BY pm.post_id, pm.position`, ids)
	if err != nil {
		return err
	}
	defer rows.Close()
	byPost := map[string][]feedMedia{}
	for rows.Next() {
		var postID string
		var position int
		var alt string
		var m feedMedia
		var width, height, duration *int
		if err := rows.Scan(&postID, &position, &alt, &m.ID, &m.Kind, &width, &height, &duration); err != nil {
			return err
		}
		m.URL = "/v1/feed/media/" + m.ID
		m.Alt = alt
		if width != nil {
			m.Width = *width
		}
		if height != nil {
			m.Height = *height
		}
		if duration != nil {
			m.DurationMS = *duration
		}
		byPost[postID] = append(byPost[postID], m)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for i := range posts {
		if media, ok := byPost[posts[i].ID]; ok {
			posts[i].Media = media
		}
	}
	return nil
}

// --- ranking ---------------------------------------------------------------

type rankedPost struct {
	post   feedPost
	score  float64
	reason string
}

// rankPosts is deliberately readable. A person can explain why a post is here:
// recency, engagement, a follow, or a topic they picked. There is no hidden
// "watch time" weight, because NEXUS does not measure watch time.
func rankPosts(posts []feedPost, v *feedViewer, now time.Time) []rankedPost {
	out := make([]rankedPost, 0, len(posts))
	for _, p := range posts {
		created, err := time.Parse(time.RFC3339, p.CreatedAt)
		if err != nil {
			// An unreadable timestamp is not a reason to promote a post: the
			// old fallback set it to `now`, which made recency 1.0 and pushed
			// a malformed row to the top of the feed. Treat it as old instead.
			created = now.Add(-30 * 24 * time.Hour)
		}
		ageHours := now.Sub(created).Hours()
		if ageHours < 0 {
			ageHours = 0
		}
		recency := math.Exp(-ageHours / 36)

		engagement := math.Log1p(float64(p.LikeCount)+2*float64(p.RepostCount)+2*float64(p.ReplyCount)) / 4
		if engagement > 1 {
			engagement = 1
		}

		affinity := 0.0
		reason := ""
		if v.FollowedUsers[p.Author.ID] {
			affinity = 1
			reason = "Вы подписаны на @" + p.Author.Username
		}
		if p.Channel != nil && v.FollowedChans[p.Channel.ID] {
			affinity = 1
			reason = "Вы подписаны на «" + p.Channel.Title + "»"
		}

		topicMatch := 0.0
		matchedTopic := ""
		for _, topic := range p.Topics {
			for _, interest := range v.Interests {
				if strings.EqualFold(topic, interest) {
					topicMatch = 1
					matchedTopic = topic
				}
			}
		}
		if topicMatch == 1 && affinity == 0 {
			reason = "Ваша тема: " + matchedTopic
		}

		verified := 0.0
		if p.Author.Verified || (p.Channel != nil && p.Channel.Verified) {
			verified = 1
		}

		// The reason has to be true. A post with no reactions is not
		// "popular", and a verified author's post is not here because of the
		// badge — it is here because it is new. Say the thing that actually
		// put it in the list.
		if reason == "" {
			switch {
			case engagement >= 0.35:
				reason = "Популярно в NEXUS"
			case verified == 1:
				reason = "Проверенный автор"
			default:
				reason = "Свежий пост"
			}
		}

		score := 0.45*recency + 0.25*engagement + 0.20*affinity + 0.10*topicMatch + 0.05*verified
		out = append(out, rankedPost{post: p, score: score, reason: reason})
	}
	sort.SliceStable(out, func(i, j int) bool {
		if math.Abs(out[i].score-out[j].score) > 1e-9 {
			return out[i].score > out[j].score
		}
		return out[i].post.ID > out[j].post.ID
	})
	return out
}

// --- cursors ---------------------------------------------------------------

func encodeFeedCursor(offset int, snapshot time.Time) string {
	raw := fmt.Sprintf("v1:%d:%d", offset, snapshot.UnixNano())
	return base64.RawURLEncoding.EncodeToString([]byte(raw))
}

func decodeFeedCursor(cursor string, now time.Time) (offset int, snapshot time.Time, err error) {
	snapshot = now
	if cursor == "" {
		return 0, snapshot, nil
	}
	raw, err := base64.RawURLEncoding.DecodeString(cursor)
	if err != nil {
		return 0, snapshot, fmt.Errorf("bad cursor")
	}
	parts := strings.Split(string(raw), ":")
	if len(parts) != 3 || parts[0] != "v1" {
		return 0, snapshot, fmt.Errorf("bad cursor")
	}
	offset, err = strconv.Atoi(parts[1])
	if err != nil || offset < 0 || offset > 100000 {
		return 0, snapshot, fmt.Errorf("bad cursor")
	}
	unix, err := strconv.ParseInt(parts[2], 10, 64)
	if err != nil {
		return 0, snapshot, fmt.Errorf("bad cursor")
	}
	snapshot = time.Unix(0, unix)
	return offset, snapshot, nil
}

func clampFeedLimit(limit int) int {
	if limit <= 0 {
		return feedPageDefault
	}
	if limit > feedPageMax {
		return feedPageMax
	}
	return limit
}

func feedSliceCursor(posts []rankedPost, offset, limit int, snapshot time.Time) ([]feedPost, string, bool) {
	if offset >= len(posts) {
		return []feedPost{}, "", false
	}
	end := offset + limit
	if end > len(posts) {
		end = len(posts)
	}
	out := make([]feedPost, 0, end-offset)
	for _, item := range posts[offset:end] {
		p := item.post
		if p.Reason == "" {
			p.Reason = item.reason
		}
		out = append(out, p)
	}
	hasMore := end < len(posts)
	next := ""
	if hasMore {
		next = encodeFeedCursor(end, snapshot)
	}
	return out, next, hasMore
}

// --- read handlers ---------------------------------------------------------

func (s *Server) FeedForYou(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedTimeline(w, r, c, "for-you")
}

func (s *Server) FeedFollowing(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedTimeline(w, r, c, "following")
}

func (s *Server) feedTimeline(w http.ResponseWriter, r *http.Request, c session.Claims, mode string) {
	ctx := r.Context()
	v, err := s.loadViewer(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "feed preferences")
		return
	}
	limit := clampFeedLimit(atoiDefault(r.URL.Query().Get("limit"), feedPageDefault))
	offset, snapshot, err := decodeFeedCursor(r.URL.Query().Get("cursor"), time.Now())
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_cursor", "cursor is not valid")
		return
	}
	sortMode := r.URL.Query().Get("sort")
	if sortMode != "top" {
		sortMode = "latest"
	}
	if mode == "for-you" && !v.Recommendations {
		mode = "following"
	}

	where := `p.created_at <= $2 AND p.created_at > $3 AND p.kind IN ('post', 'quote', 'repost') AND ` + feedChannelVisible
	args := []any{snapshot, snapshot.Add(-feedWindow)}
	if mode == "following" {
		where += ` AND (
			p.author_id = $1 OR
			(p.channel_id IS NOT NULL AND p.channel_id IN (
				SELECT target_id FROM feed_follows
				WHERE follower_id = $1 AND target_type = 'channel')) OR
			p.author_id IN (
				SELECT target_id FROM feed_follows
				WHERE follower_id = $1 AND target_type = 'user'))`
	}

	posts, err := s.feedPosts(ctx, c.UserID, where, args, "p.created_at DESC", feedCandidateLimit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "feed")
		return
	}

	filtered := make([]feedPost, 0, len(posts))
	for _, p := range posts {
		if v.Blocked[p.Author.ID] || v.MutedAuthors[p.Author.ID] || v.MutedPosts[p.ID] {
			continue
		}
		if p.Channel != nil && (v.MutedChannels[p.Channel.ID] || v.Blocked[p.Channel.ID]) {
			continue
		}
		mutedTopic := false
		for _, topic := range p.Topics {
			if v.MutedTopics[strings.ToLower(topic)] {
				mutedTopic = true
			}
		}
		if mutedTopic {
			continue
		}
		filtered = append(filtered, p)
	}

	ranked := rankPosts(filtered, v, time.Now())
	if sortMode == "latest" {
		sort.SliceStable(ranked, func(i, j int) bool {
			return ranked[i].post.CreatedAt > ranked[j].post.CreatedAt
		})
	}
	if mode == "following" {
		for i := range ranked {
			ranked[i].reason = ""
		}
	}
	page, next, hasMore := feedSliceCursor(ranked, offset, limit, snapshot)
	writeJSON(w, http.StatusOK, feedPage{
		Posts: page, NextCursor: next, HasMore: hasMore, Mode: mode, Sort: sortMode,
	})
}

func (s *Server) FeedPost(w http.ResponseWriter, r *http.Request, c session.Claims) {
	post, err := s.loadFeedPost(r.Context(), c.UserID, r.PathValue("id"))
	if err != nil {
		if isNoRows(err) {
			writeError(w, http.StatusNotFound, "not_found", "post not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "post")
		return
	}
	writeJSON(w, http.StatusOK, post)
}

func (s *Server) loadFeedPost(ctx context.Context, viewer, id string) (*feedPost, error) {
	posts, err := s.feedPosts(ctx, viewer, "p.id = $2", []any{id}, "p.created_at DESC", 1)
	if err != nil {
		return nil, err
	}
	if len(posts) == 0 {
		return nil, pgx.ErrNoRows
	}
	post := &posts[0]
	// A private channel's post is not public just because its id leaked into a
	// screenshot. Only administrators and followers may open it.
	if post.Channel != nil && post.Channel.Private {
		var allowed bool
		_ = s.pool.QueryRow(ctx, `
			SELECT EXISTS (SELECT 1 FROM feed_channel_admins
			               WHERE channel_id = $1 AND user_id = $2)
			    OR EXISTS (SELECT 1 FROM feed_follows
			               WHERE follower_id = $2 AND target_type = 'channel' AND target_id = $1)`,
			post.Channel.ID, viewer).Scan(&allowed)
		if !allowed {
			return nil, pgx.ErrNoRows
		}
	}
	return post, nil
}

func (s *Server) FeedComments(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	root := r.PathValue("id")
	if _, err := s.loadFeedPost(ctx, c.UserID, root); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "post not found")
		return
	}
	limit := clampFeedLimit(atoiDefault(r.URL.Query().Get("limit"), 30))
	before := r.URL.Query().Get("before")
	where := `p.kind = 'reply' AND p.root_id = $2`
	args := []any{root}
	if before != "" {
		ts, err := time.Parse(time.RFC3339, before)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_cursor", "before must be RFC3339")
			return
		}
		where += ` AND p.created_at < $3`
		args = append(args, ts)
	}
	posts, err := s.feedPosts(ctx, c.UserID, where, args, "p.created_at ASC", limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "comments")
		return
	}
	next := ""
	if len(posts) == limit {
		next = posts[len(posts)-1].CreatedAt
	}
	writeJSON(w, http.StatusOK, map[string]any{"comments": posts, "next_before": next})
}

func (s *Server) FeedProfile(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	id := r.PathValue("id")
	var (
		username, bio, banner, avatar *string
		displayName                   string
		createdAt                     time.Time
		verified                      bool
	)
	err := s.pool.QueryRow(ctx, `
		SELECT u.username, u.display_name, u.bio, u.banner_media_id, u.avatar_media_id, u.created_at,
		       (u.verified OR EXISTS (
		           SELECT 1 FROM feed_verifications v
		           WHERE v.subject_type = 'user' AND v.subject_id = u.id AND v.revoked_at IS NULL))
		FROM users u WHERE u.id = $1 AND u.deleted_at IS NULL`, id).
		Scan(&username, &displayName, &bio, &banner, &avatar, &createdAt, &verified)
	if err != nil {
		if isNoRows(err) {
			writeError(w, http.StatusNotFound, "not_found", "user not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "profile")
		return
	}
	var followers, following, posts int
	_ = s.pool.QueryRow(ctx, `SELECT count(*) FROM feed_follows WHERE target_type = 'user' AND target_id = $1`, id).Scan(&followers)
	_ = s.pool.QueryRow(ctx, `SELECT count(*) FROM feed_follows WHERE follower_id = $1`, id).Scan(&following)
	_ = s.pool.QueryRow(ctx, `SELECT count(*) FROM posts WHERE author_id = $1 AND deleted_at IS NULL AND kind <> 'reply'`, id).Scan(&posts)

	isFollowing := false
	_ = s.pool.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM feed_follows
		WHERE follower_id = $1 AND target_type = 'user' AND target_id = $2)`, c.UserID, id).Scan(&isFollowing)

	var pinned *feedPost
	pinnedPosts, err := s.feedPosts(ctx, c.UserID, `p.author_id = $2 AND p.pinned AND p.channel_id IS NULL`, []any{id}, "p.created_at DESC", 1)
	if err == nil && len(pinnedPosts) > 0 {
		pinned = &pinnedPosts[0]
	}

	profile := map[string]any{
		"id": id, "display_name": displayName, "verified": verified,
		"followers": followers, "following": following, "posts": posts,
		"is_following": isFollowing, "is_me": id == c.UserID,
		"created_at": createdAt.UTC().Format(time.RFC3339),
	}
	if username != nil {
		profile["username"] = *username
	}
	if bio != nil {
		profile["bio"] = *bio
	}
	if banner != nil {
		profile["banner_url"] = "/v1/feed/media/" + *banner
	}
	if avatar != nil {
		profile["avatar_url"] = "/v1/feed/media/" + *avatar
	}
	if pinned != nil {
		profile["pinned"] = pinned
	}
	writeJSON(w, http.StatusOK, profile)
}

func (s *Server) FeedUserPosts(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	id := r.PathValue("id")
	tab := r.URL.Query().Get("tab")
	limit := clampFeedLimit(atoiDefault(r.URL.Query().Get("limit"), feedPageDefault))
	before := r.URL.Query().Get("before")

	where := `p.author_id = $2`
	switch tab {
	case "replies":
		where += ` AND p.kind = 'reply'`
	case "media":
		where += ` AND EXISTS (SELECT 1 FROM post_media pm WHERE pm.post_id = p.id)`
	default:
		where += ` AND p.kind IN ('post', 'quote')`
	}
	where += ` AND ` + feedChannelVisible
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
		writeError(w, http.StatusInternalServerError, "internal", "profile posts")
		return
	}
	next := ""
	if len(posts) == limit {
		next = posts[len(posts)-1].CreatedAt
	}
	writeJSON(w, http.StatusOK, map[string]any{"posts": posts, "next_before": next})
}

func (s *Server) FeedFollowers(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedFollowList(w, r, c, true)
}

func (s *Server) FeedFollowingList(w http.ResponseWriter, r *http.Request, c session.Claims) {
	s.feedFollowList(w, r, c, false)
}

func (s *Server) feedFollowList(w http.ResponseWriter, r *http.Request, c session.Claims, followers bool) {
	ctx := r.Context()
	id := r.PathValue("id")
	query := `
		SELECT u.id, u.username, u.display_name,
		       (u.verified OR EXISTS (
		           SELECT 1 FROM feed_verifications v
		           WHERE v.subject_type = 'user' AND v.subject_id = u.id AND v.revoked_at IS NULL))
		FROM feed_follows f
		JOIN users u ON u.id = f.follower_id
		WHERE f.target_type = 'user' AND f.target_id = $1
		ORDER BY f.created_at DESC LIMIT 100`
	if !followers {
		query = `
			SELECT u.id, u.username, u.display_name,
			       (u.verified OR EXISTS (
			           SELECT 1 FROM feed_verifications v
			           WHERE v.subject_type = 'user' AND v.subject_id = u.id AND v.revoked_at IS NULL))
			FROM feed_follows f
			JOIN users u ON u.id = f.target_id AND f.target_type = 'user'
			WHERE f.follower_id = $1
			ORDER BY f.created_at DESC LIMIT 100`
	}
	rows, err := s.pool.Query(ctx, query, id)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "follow list")
		return
	}
	defer rows.Close()
	out := []map[string]any{}
	for rows.Next() {
		var uid, displayName string
		var username *string
		var verified bool
		if err := rows.Scan(&uid, &username, &displayName, &verified); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "follow list")
			return
		}
		item := map[string]any{"id": uid, "display_name": displayName, "verified": verified}
		if username != nil {
			item["username"] = *username
		}
		out = append(out, item)
	}
	writeJSON(w, http.StatusOK, map[string]any{"users": out})
}

func (s *Server) FeedSearch(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	if len([]rune(q)) < 2 || len([]rune(q)) > 64 {
		writeError(w, http.StatusBadRequest, "invalid_query", "q must be 2..64 characters")
		return
	}
	kind := r.URL.Query().Get("type")
	like := "%" + q + "%"

	result := map[string]any{}
	if kind == "" || kind == "posts" || kind == "all" {
		posts, err := s.feedPosts(ctx, c.UserID,
			`p.body ILIKE $2 AND p.kind IN ('post', 'quote') AND `+feedChannelVisible,
			[]any{like}, "p.created_at DESC", 20)
		if err == nil {
			result["posts"] = posts
		}
	}
	if kind == "" || kind == "users" || kind == "all" {
		rows, err := s.pool.Query(ctx, `
			SELECT id, username, display_name,
			       (verified OR EXISTS (
			           SELECT 1 FROM feed_verifications v
			           WHERE v.subject_type = 'user' AND v.subject_id = users.id AND v.revoked_at IS NULL))
			FROM users
			WHERE deleted_at IS NULL AND (username ILIKE $1 OR display_name ILIKE $1)
			ORDER BY display_name LIMIT 20`, like)
		if err == nil {
			users := []map[string]any{}
			for rows.Next() {
				var id, displayName string
				var username *string
				var verified bool
				if err := rows.Scan(&id, &username, &displayName, &verified); err == nil {
					item := map[string]any{"id": id, "display_name": displayName, "verified": verified}
					if username != nil {
						item["username"] = *username
					}
					users = append(users, item)
				}
			}
			rows.Close()
			result["users"] = users
		}
	}
	if kind == "" || kind == "channels" || kind == "all" {
		// A private channel is searchable only by people who already belong to
		// it. Its handle and title are not public metadata: a search result is
		// enough to confirm that a channel exists, and that is exactly what a
		// private channel promises not to leak.
		rows, err := s.pool.Query(ctx, `
			SELECT c.id, c.handle, c.title, c.description, c.is_private,
			       EXISTS (SELECT 1 FROM feed_verifications v
			               WHERE v.subject_type = 'channel' AND v.subject_id = c.id AND v.revoked_at IS NULL)
			FROM feed_channels c
			WHERE (c.handle ILIKE $1 OR c.title ILIKE $1)
			  AND (NOT c.is_private
			       OR EXISTS (SELECT 1 FROM feed_channel_admins a
			                  WHERE a.channel_id = c.id AND a.user_id = $2)
			       OR EXISTS (SELECT 1 FROM feed_follows f
			                  WHERE f.target_type = 'channel' AND f.target_id = c.id
			                    AND f.follower_id = $2))
			ORDER BY c.created_at DESC LIMIT 20`, like, c.UserID)
		if err == nil {
			channels := []map[string]any{}
			for rows.Next() {
				var id, handle, title, description string
				var private, verified bool
				if err := rows.Scan(&id, &handle, &title, &description, &private, &verified); err == nil {
					channels = append(channels, map[string]any{
						"id": id, "handle": handle, "title": title,
						"description": description, "verified": verified,
						"private": private,
					})
				}
			}
			rows.Close()
			result["channels"] = channels
		}
	}
	if kind == "" || kind == "hashtags" || kind == "all" {
		rows, err := s.pool.Query(ctx, `
			SELECT tag, post_count FROM hashtags WHERE tag ILIKE $1
			ORDER BY post_count DESC LIMIT 20`, "%"+strings.ToLower(strings.TrimPrefix(q, "#"))+"%")
		if err == nil {
			tags := []map[string]any{}
			for rows.Next() {
				var tag string
				var count int
				if err := rows.Scan(&tag, &count); err == nil {
					tags = append(tags, map[string]any{"tag": tag, "posts": count})
				}
			}
			rows.Close()
			result["hashtags"] = tags
		}
	}
	writeJSON(w, http.StatusOK, result)
}

func (s *Server) FeedTrends(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	rows, err := s.pool.Query(ctx, `
		SELECT h.tag,
		       count(*) FILTER (WHERE p.created_at > now() - interval '24 hours') AS day,
		       count(*) FILTER (WHERE p.created_at > now() - interval '6 hours') AS recent
		FROM post_hashtags ph
		JOIN posts p ON p.id = ph.post_id AND p.deleted_at IS NULL
		JOIN hashtags h ON h.tag = ph.tag
		WHERE p.created_at > now() - interval '24 hours'
		  AND (p.channel_id IS NULL OR NOT EXISTS (
		          SELECT 1 FROM feed_channels c WHERE c.id = p.channel_id AND c.is_private))
		GROUP BY h.tag
		HAVING count(*) >= 2
		ORDER BY recent DESC, day DESC
		LIMIT 12`)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trends")
		return
	}
	defer rows.Close()
	topics := []map[string]any{}
	for rows.Next() {
		var tag string
		var day, recent int
		if err := rows.Scan(&tag, &day, &recent); err == nil {
			topics = append(topics, map[string]any{"tag": tag, "posts": day, "recent": recent})
		}
	}
	posts, _ := s.feedPosts(ctx, c.UserID,
		`p.created_at > now() - interval '24 hours' AND p.kind IN ('post', 'quote') AND `+feedChannelVisible,
		nil, "(p.like_count + 2*p.repost_count + 2*p.reply_count) DESC, p.created_at DESC", 5)
	writeJSON(w, http.StatusOK, map[string]any{"topics": topics, "posts": posts})
}

func (s *Server) FeedPreferences(w http.ResponseWriter, r *http.Request, c session.Claims) {
	v, err := s.loadViewer(r.Context(), c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "preferences")
		return
	}
	writeJSON(w, http.StatusOK, feedPreferences{
		Interests: v.Interests, Languages: v.Languages,
		Recommendations: v.Recommendations, Autoplay: v.Autoplay,
	})
}

func (s *Server) FeedNotifications(w http.ResponseWriter, r *http.Request, c session.Claims) {
	rows, err := s.pool.Query(r.Context(), `
		SELECT n.id, n.kind, n.post_id, n.body, n.read_at, n.created_at,
		       u.id, u.username, u.display_name
		FROM feed_notifications n
		LEFT JOIN users u ON u.id = n.actor_id
		WHERE n.user_id = $1
		ORDER BY n.created_at DESC LIMIT 50`, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "notifications")
		return
	}
	defer rows.Close()
	items := []map[string]any{}
	unread := 0
	for rows.Next() {
		var id, kind, body string
		var postID *string
		var readAt *time.Time
		var createdAt time.Time
		var actorID, username, displayName *string
		if err := rows.Scan(&id, &kind, &postID, &body, &readAt, &createdAt,
			&actorID, &username, &displayName); err != nil {
			continue
		}
		if readAt == nil {
			unread++
		}
		item := map[string]any{
			"id": id, "kind": kind, "body": body,
			"read": readAt != nil, "created_at": createdAt.UTC().Format(time.RFC3339),
		}
		if postID != nil {
			item["post_id"] = *postID
		}
		if actorID != nil {
			actor := map[string]any{"id": *actorID}
			if username != nil {
				actor["username"] = *username
			}
			if displayName != nil {
				actor["display_name"] = *displayName
			}
			item["actor"] = actor
		}
		items = append(items, item)
	}
	writeJSON(w, http.StatusOK, map[string]any{"notifications": items, "unread": unread})
}

func (s *Server) FeedReadNotifications(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if _, err := s.pool.Exec(r.Context(), `
		UPDATE feed_notifications SET read_at = now()
		WHERE user_id = $1 AND read_at IS NULL`, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "notifications")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func atoiDefault(raw string, fallback int) int {
	if raw == "" {
		return fallback
	}
	value, err := strconv.Atoi(raw)
	if err != nil {
		return fallback
	}
	return value
}
