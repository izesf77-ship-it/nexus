package mvp

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"mime/multipart"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

type testAuthor struct {
	ID          string `json:"id"`
	Username    string `json:"username"`
	DisplayName string `json:"display_name"`
	Verified    bool   `json:"verified"`
}

type testMedia struct {
	ID     string `json:"id"`
	Kind   string `json:"kind"`
	URL    string `json:"url"`
	Width  int    `json:"width"`
	Height int    `json:"height"`
}

type testPost struct {
	ID            string       `json:"id"`
	Kind          string       `json:"kind"`
	Body          string       `json:"body"`
	Author        testAuthor   `json:"author"`
	Channel       *testChannel `json:"channel"`
	Media         []testMedia  `json:"media"`
	Topics        []string     `json:"topics"`
	CreatedAt     string       `json:"created_at"`
	EditedAt      string       `json:"edited_at"`
	LikeCount     int          `json:"like_count"`
	ReplyCount    int          `json:"reply_count"`
	RepostCount   int          `json:"repost_count"`
	BookmarkCount int          `json:"bookmark_count"`
	Liked         bool         `json:"liked"`
	Bookmarked    bool         `json:"bookmarked"`
	Reposted      bool         `json:"reposted"`
	Pinned        bool         `json:"pinned"`
	ReplyTo       string       `json:"reply_to"`
	Depth         int          `json:"depth"`
	RepostOf      *testPost    `json:"repost_of"`
	Reason        string       `json:"reason"`
}

type testChannel struct {
	ID       string `json:"id"`
	Handle   string `json:"handle"`
	Title    string `json:"title"`
	Verified bool   `json:"verified"`
	Private  bool   `json:"private"`
}

type testPage struct {
	Posts      []testPost `json:"posts"`
	NextCursor string     `json:"next_cursor"`
	HasMore    bool       `json:"has_more"`
	Mode       string     `json:"mode"`
	Sort       string     `json:"sort"`
}

func (e *env) feedPost(token, deviceID string, body map[string]any) testPost {
	e.t.Helper()
	var post testPost
	e.do(http.MethodPost, "/v1/feed/posts", token, deviceID, body, http.StatusCreated, &post)
	return post
}

func (e *env) feedPage(path, token, deviceID string) testPage {
	e.t.Helper()
	var page testPage
	e.do(http.MethodGet, path, token, deviceID, nil, http.StatusOK, &page)
	return page
}

func (e *env) uploadMedia(token, deviceID, filename string, data []byte) (int, []byte) {
	e.t.Helper()
	var buf bytes.Buffer
	writer := multipart.NewWriter(&buf)
	part, err := writer.CreateFormFile("file", filename)
	if err != nil {
		e.t.Fatal(err)
	}
	if _, err := part.Write(data); err != nil {
		e.t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		e.t.Fatal(err)
	}
	req, err := http.NewRequest(http.MethodPost, e.http.URL+"/v1/feed/media", &buf)
	if err != nil {
		e.t.Fatal(err)
	}
	req.Header.Set("Content-Type", writer.FormDataContentType())
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Device-Id", deviceID)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer resp.Body.Close()
	out, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, out
}

func (e *env) feedDevice(acc account, name string) device {
	e.t.Helper()
	return e.login(acc, delivery.NewULID(), name)
}

func TestFeedPostLifecycle(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicefeed"), "Alice iPhone")
	bob := e.feedDevice(e.register("bobfeed"), "Bob iPhone")

	post := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "alice-post-1",
		"body":           "Первый пост в NEXUS FEED #nexus",
		"topics":         []string{"tech"},
	})
	if post.ID == "" || post.Author.Username != "alicefeed" {
		t.Fatalf("unexpected post: %+v", post)
	}
	if post.Body == "" || post.Kind != "post" {
		t.Fatalf("unexpected body/kind: %+v", post)
	}

	// The same client_post_id must return the same post, not a duplicate.
	var retry testPost
	e.do(http.MethodPost, "/v1/feed/posts", alice.Token, alice.ID, map[string]any{
		"client_post_id": "alice-post-1",
		"body":           "Первый пост в NEXUS FEED #nexus",
	}, http.StatusOK, &retry)
	if retry.ID != post.ID {
		t.Fatalf("idempotency broken: %s != %s", retry.ID, post.ID)
	}

	var like map[string]any
	e.do(http.MethodPost, "/v1/feed/posts/"+post.ID+"/like", bob.Token, bob.ID, nil, http.StatusOK, &like)
	if like["liked"] != true || int(like["like_count"].(float64)) != 1 {
		t.Fatalf("like: %+v", like)
	}
	// Double tap is not a second like.
	e.do(http.MethodPost, "/v1/feed/posts/"+post.ID+"/like", bob.Token, bob.ID, nil, http.StatusOK, &like)
	if int(like["like_count"].(float64)) != 1 || like["changed"] != false {
		t.Fatalf("double like changed the counter: %+v", like)
	}

	var bookmark map[string]any
	e.do(http.MethodPost, "/v1/feed/posts/"+post.ID+"/bookmark", bob.Token, bob.ID, nil, http.StatusOK, &bookmark)
	if bookmark["bookmarked"] != true || int(bookmark["bookmark_count"].(float64)) != 1 {
		t.Fatalf("bookmark: %+v", bookmark)
	}

	var repost map[string]any
	e.do(http.MethodPost, "/v1/feed/posts/"+post.ID+"/repost", bob.Token, bob.ID, nil, http.StatusOK, &repost)
	if int(repost["repost_count"].(float64)) != 1 {
		t.Fatalf("repost: %+v", repost)
	}
	e.do(http.MethodPost, "/v1/feed/posts/"+post.ID+"/repost", bob.Token, bob.ID, nil, http.StatusOK, &repost)
	if int(repost["repost_count"].(float64)) != 1 || repost["changed"] != false {
		t.Fatalf("double repost changed the counter: %+v", repost)
	}

	comment := e.feedPost(bob.Token, bob.ID, map[string]any{
		"client_post_id": "bob-comment-1",
		"body":           "Согласен",
		"reply_to":       post.ID,
	})
	if comment.Kind != "reply" || comment.Depth != 1 || comment.ReplyTo != post.ID {
		t.Fatalf("comment shape: %+v", comment)
	}

	var comments struct {
		Comments []testPost `json:"comments"`
	}
	e.do(http.MethodGet, "/v1/feed/posts/"+post.ID+"/comments", bob.Token, bob.ID, nil, http.StatusOK, &comments)
	if len(comments.Comments) != 1 || comments.Comments[0].ID != comment.ID {
		t.Fatalf("comments: %+v", comments)
	}

	// A different person cannot edit somebody else's post.
	e.do(http.MethodPatch, "/v1/feed/posts/"+post.ID, bob.Token, bob.ID,
		map[string]any{"body": "подмена"}, http.StatusForbidden, nil)

	var edited testPost
	e.do(http.MethodPatch, "/v1/feed/posts/"+post.ID, alice.Token, alice.ID,
		map[string]any{"body": "Первый пост, исправленный"}, http.StatusOK, &edited)
	if edited.EditedAt == "" || !strings.Contains(edited.Body, "исправленный") {
		t.Fatalf("edit: %+v", edited)
	}

	e.do(http.MethodDelete, "/v1/feed/posts/"+post.ID, alice.Token, alice.ID, nil, http.StatusNoContent, nil)
	e.do(http.MethodGet, "/v1/feed/posts/"+post.ID, bob.Token, bob.ID, nil, http.StatusNotFound, nil)
}

func TestFeedFollowingPaginationAndOrder(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicepage"), "Alice")
	bob := e.feedDevice(e.register("bobpage"), "Bob")
	carol := e.feedDevice(e.register("carolpage"), "Carol")

	e.do(http.MethodPost, "/v1/feed/users/"+alice.Acc.UserID+"/follow", bob.Token, bob.ID, nil, http.StatusOK, nil)

	var created []string
	for i := 0; i < 25; i++ {
		post := e.feedPost(alice.Token, alice.ID, map[string]any{
			"client_post_id": "page-" + string(rune('a'+i)),
			"body":           "Пост номер " + string(rune('a'+i)),
		})
		created = append(created, post.ID)
	}

	first := e.feedPage("/v1/feed/following?limit=10", bob.Token, bob.ID)
	if len(first.Posts) != 10 || !first.HasMore || first.NextCursor == "" {
		t.Fatalf("first page: %d posts, more=%v cursor=%q", len(first.Posts), first.HasMore, first.NextCursor)
	}
	second := e.feedPage("/v1/feed/following?limit=10&cursor="+first.NextCursor, bob.Token, bob.ID)
	if len(second.Posts) != 10 || !second.HasMore {
		t.Fatalf("second page: %d posts, more=%v", len(second.Posts), second.HasMore)
	}
	seen := map[string]bool{}
	for _, post := range append(first.Posts, second.Posts...) {
		if seen[post.ID] {
			t.Fatalf("duplicate post across pages: %s", post.ID)
		}
		seen[post.ID] = true
	}

	// Carol follows nobody: her "following" feed is empty even though the
	// posts exist.
	empty := e.feedPage("/v1/feed/following", carol.Token, carol.ID)
	if len(empty.Posts) != 0 {
		t.Fatalf("carol sees %d posts without following anyone", len(empty.Posts))
	}

	// For You still finds public posts without a follow.
	forYou := e.feedPage("/v1/feed/for-you", carol.Token, carol.ID)
	if len(forYou.Posts) == 0 {
		t.Fatal("for-you is empty for a new account with public posts available")
	}
	if forYou.Posts[0].Reason == "" {
		t.Fatalf("recommendation has no explanation: %+v", forYou.Posts[0])
	}
}

func TestFeedThreadDepthLimit(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicethread"), "Alice")
	root := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "root", "body": "root",
	})

	parent := root.ID
	for depth := 1; depth <= 3; depth++ {
		reply := e.feedPost(alice.Token, alice.ID, map[string]any{
			"client_post_id": "reply-" + string(rune('0'+depth)),
			"body":           "reply",
			"reply_to":       parent,
		})
		if reply.Depth != depth {
			t.Fatalf("depth %d, got %d", depth, reply.Depth)
		}
		parent = reply.ID
	}

	var errBody map[string]any
	e.do(http.MethodPost, "/v1/feed/posts", alice.Token, alice.ID, map[string]any{
		"client_post_id": "too-deep", "body": "fourth", "reply_to": parent,
	}, http.StatusBadRequest, &errBody)
	if errBody["code"] != "thread_too_deep" {
		t.Fatalf("expected thread_too_deep, got %+v", errBody)
	}
}

func TestFeedMediaUploadAndOwnership(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicemedia"), "Alice")
	bob := e.feedDevice(e.register("bobmedia"), "Bob")

	png, err := base64.StdEncoding.DecodeString(
		"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
	if err != nil {
		t.Fatal(err)
	}
	status, raw := e.uploadMedia(alice.Token, alice.ID, "pixel.png", png)
	if status != http.StatusCreated {
		t.Fatalf("upload status %d: %s", status, raw)
	}
	var media testMedia
	if err := json.Unmarshal(raw, &media); err != nil {
		t.Fatal(err)
	}
	if media.Kind != "image" || media.Width != 1 || media.Height != 1 {
		t.Fatalf("media: %+v", media)
	}

	// Public bytes are served without a token, with the sniffed type.
	resp, err := http.Get(e.http.URL + media.URL)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !bytes.Equal(body, png) {
		t.Fatalf("media bytes: status %d, %d bytes", resp.StatusCode, len(body))
	}
	if ct := resp.Header.Get("Content-Type"); ct != "image/png" {
		t.Fatalf("content type %q", ct)
	}
	if resp.Header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatal("missing nosniff on public media")
	}

	// Somebody else's upload cannot be attached to your post.
	var invalid map[string]any
	e.do(http.MethodPost, "/v1/feed/posts", bob.Token, bob.ID, map[string]any{
		"client_post_id": "steal", "body": "look", "media_ids": []string{media.ID},
	}, http.StatusBadRequest, &invalid)
	if invalid["code"] != "invalid_media" {
		t.Fatalf("foreign media: %+v", invalid)
	}

	post := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "with-media", "body": "photo", "media_ids": []string{media.ID},
	})
	if len(post.Media) != 1 || post.Media[0].ID != media.ID {
		t.Fatalf("post media: %+v", post.Media)
	}

	// SVG is a script container, not an image.
	svg := []byte(`<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>`)
	if status, _ := e.uploadMedia(alice.Token, alice.ID, "x.svg", svg); status != http.StatusUnsupportedMediaType {
		t.Fatalf("svg upload status %d", status)
	}
}

func TestFeedChannelsPermissionsAndPrivacy(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicechan"), "Alice")
	bob := e.feedDevice(e.register("bobchan"), "Bob")

	var channel struct {
		ID     string `json:"id"`
		Handle string `json:"handle"`
		Title  string `json:"title"`
	}
	e.do(http.MethodPost, "/v1/feed/channels", alice.Token, alice.ID, map[string]any{
		"handle": "nexus_news", "title": "NEXUS News", "description": "official-ish",
	}, http.StatusCreated, &channel)
	if channel.ID == "" || channel.Handle != "nexus_news" {
		t.Fatalf("channel: %+v", channel)
	}

	// A non-admin cannot post as the channel.
	e.do(http.MethodPost, "/v1/feed/posts", bob.Token, bob.ID, map[string]any{
		"client_post_id": "bob-channel", "body": "hijack", "channel_id": channel.ID,
	}, http.StatusForbidden, nil)

	post := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "channel-post", "body": "Новость канала", "channel_id": channel.ID,
	})
	if post.Channel == nil || post.Channel.ID != channel.ID {
		t.Fatalf("channel post: %+v", post)
	}

	// Following the channel puts its posts into "Добавлены".
	e.do(http.MethodPost, "/v1/feed/channels/"+channel.ID+"/follow", bob.Token, bob.ID, nil, http.StatusOK, nil)
	page := e.feedPage("/v1/feed/following", bob.Token, bob.ID)
	found := false
	for _, item := range page.Posts {
		if item.ID == post.ID {
			found = true
		}
	}
	if !found {
		t.Fatal("channel post is missing from the following feed")
	}

	// A private channel cannot be followed without an invite, and its posts
	// must not leak into For You.
	var private struct {
		ID string `json:"id"`
	}
	e.do(http.MethodPost, "/v1/feed/channels", alice.Token, alice.ID, map[string]any{
		"handle": "closed_room", "title": "Closed", "private": true,
	}, http.StatusCreated, &private)
	e.do(http.MethodPost, "/v1/feed/channels/"+private.ID+"/follow", bob.Token, bob.ID, nil, http.StatusForbidden, nil)
	e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "private-post", "body": "secret channel post", "channel_id": private.ID,
	})
	forYou := e.feedPage("/v1/feed/for-you", bob.Token, bob.ID)
	for _, item := range forYou.Posts {
		if item.Channel != nil && item.Channel.ID == private.ID {
			t.Fatal("private channel post leaked into For You")
		}
	}
}

func TestFeedSearchTrendsAndPreferences(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicesearch"), "Alice")
	bob := e.feedDevice(e.register("bobsearch"), "Bob")

	post := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "search-1",
		"body":           "Разбираем MLS и #privacy в мессенджере",
		"topics":         []string{"ai"},
	})
	if len(post.Topics) != 1 || post.Topics[0] != "ai" {
		t.Fatalf("topics: %+v", post.Topics)
	}

	var search struct {
		Posts    []testPost   `json:"posts"`
		Users    []testAuthor `json:"users"`
		Hashtags []struct {
			Tag string `json:"tag"`
		} `json:"hashtags"`
	}
	e.do(http.MethodGet, "/v1/feed/search?q=MLS", bob.Token, bob.ID, nil, http.StatusOK, &search)
	if len(search.Posts) == 0 || search.Posts[0].ID != post.ID {
		t.Fatalf("search posts: %+v", search.Posts)
	}
	e.do(http.MethodGet, "/v1/feed/search?q=alicesearch", bob.Token, bob.ID, nil, http.StatusOK, &search)
	if len(search.Users) == 0 {
		t.Fatal("user search returned nothing")
	}

	var trends struct {
		Topics []struct {
			Tag string `json:"tag"`
		} `json:"topics"`
	}
	e.do(http.MethodGet, "/v1/feed/trends", bob.Token, bob.ID, nil, http.StatusOK, &trends)
	// One post is below the "at least two posts" threshold, so trends is empty;
	// this asserts the threshold instead of pretending a single post trends.
	if len(trends.Topics) != 0 {
		t.Fatalf("a single post should not trend: %+v", trends.Topics)
	}

	var prefs feedPreferences
	e.do(http.MethodPut, "/v1/feed/preferences", bob.Token, bob.ID, map[string]any{
		"interests": []string{"ai", "design"}, "languages": []string{"ru", "en"},
		"recommendations": false, "autoplay": "wifi",
	}, http.StatusOK, &prefs)
	if len(prefs.Interests) != 2 || prefs.Recommendations {
		t.Fatalf("preferences: %+v", prefs)
	}
	// With recommendations off, For You must fall back to the chronological
	// following feed, not keep ranking.
	page := e.feedPage("/v1/feed/for-you", bob.Token, bob.ID)
	if page.Mode != "following" {
		t.Fatalf("recommendations off, mode=%q", page.Mode)
	}
}

func TestFeedFeedbackHidesAuthor(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicehide"), "Alice")
	bob := e.feedDevice(e.register("bobhide"), "Bob")

	post := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "hidden-1", "body": "не показывать это",
	})
	e.do(http.MethodPost, "/v1/feed/feedback", bob.Token, bob.ID, map[string]any{
		"target_type": "author", "target_id": alice.Acc.UserID, "kind": "mute",
	}, http.StatusNoContent, nil)

	page := e.feedPage("/v1/feed/for-you", bob.Token, bob.ID)
	for _, item := range page.Posts {
		if item.ID == post.ID {
			t.Fatal("muted author still appears in For You")
		}
	}
}

func TestFeedCursorAndPayloadValidation(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicevalid"), "Alice")

	e.do(http.MethodGet, "/v1/feed/for-you?cursor=not-a-cursor", alice.Token, alice.ID,
		nil, http.StatusBadRequest, nil)
	e.do(http.MethodPost, "/v1/feed/posts", alice.Token, alice.ID, map[string]any{
		"client_post_id": "empty", "body": "   ",
	}, http.StatusBadRequest, nil)
	e.do(http.MethodPost, "/v1/feed/posts", alice.Token, alice.ID, map[string]any{
		"client_post_id": "no-id",
	}, http.StatusBadRequest, nil)
}

// A quote chain used to be hydrated recursively without a floor: the response
// for C carried B's quote of A, and each extra hop cost another query. One
// level is what the client renders, so one level is what the server sends.
func TestFeedQuoteChainStopsAtOneLevel(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicequote"), "Alice")
	bob := e.feedDevice(e.register("bobquote"), "Bob")

	a := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "quote-a", "body": "первый",
	})
	b := e.feedPost(bob.Token, bob.ID, map[string]any{
		"client_post_id": "quote-b", "body": "цитирую первый", "quote_of": a.ID,
	})
	c := e.feedPost(alice.Token, alice.ID, map[string]any{
		"client_post_id": "quote-c", "body": "цитирую второй", "quote_of": b.ID,
	})
	if c.RepostOf == nil || c.RepostOf.ID != b.ID {
		t.Fatalf("quote is not attached: %+v", c.RepostOf)
	}
	if c.RepostOf.RepostOf != nil {
		t.Fatalf("quote of a quote leaked into the payload: %+v", c.RepostOf.RepostOf)
	}
	if c.RepostOf.Body != b.Body {
		t.Fatalf("quoted body lost: %q", c.RepostOf.Body)
	}
}

// A private channel is not "hidden in the UI". Its handle must not surface in
// search for strangers, and a hashtag used only behind a closed door must not
// become a public trend.
func TestFeedPrivateChannelStaysOutOfSearchAndTrends(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicepriv"), "Alice")
	bob := e.feedDevice(e.register("bobpriv"), "Bob")

	var channel struct {
		ID     string `json:"id"`
		Handle string `json:"handle"`
	}
	e.do(http.MethodPost, "/v1/feed/channels", alice.Token, alice.ID, map[string]any{
		"handle": "hidden_room", "title": "Закрытая комната", "private": true,
	}, http.StatusCreated, &channel)

	for i, body := range []string{"первый секрет #hidden_tag", "второй секрет #hidden_tag"} {
		e.feedPost(alice.Token, alice.ID, map[string]any{
			"client_post_id": "private-tagged-" + string(rune('a'+i)),
			"body":           body,
			"channel_id":     channel.ID,
		})
	}

	type searchResult struct {
		Channels []struct {
			ID      string `json:"id"`
			Private bool   `json:"private"`
		} `json:"channels"`
	}
	var asAdmin searchResult
	e.do(http.MethodGet, "/v1/feed/search?q=hidden_room", alice.Token, alice.ID, nil, http.StatusOK, &asAdmin)
	if len(asAdmin.Channels) != 1 || asAdmin.Channels[0].ID != channel.ID || !asAdmin.Channels[0].Private {
		t.Fatalf("admin must find the private channel: %+v", asAdmin.Channels)
	}

	var asStranger searchResult
	e.do(http.MethodGet, "/v1/feed/search?q=hidden_room", bob.Token, bob.ID, nil, http.StatusOK, &asStranger)
	if len(asStranger.Channels) != 0 {
		t.Fatalf("private channel leaked into a stranger's search: %+v", asStranger.Channels)
	}

	var trends struct {
		Topics []struct {
			Tag string `json:"tag"`
		} `json:"topics"`
	}
	e.do(http.MethodGet, "/v1/feed/trends", bob.Token, bob.ID, nil, http.StatusOK, &trends)
	for _, topic := range trends.Topics {
		if topic.Tag == "hidden_tag" {
			t.Fatal("hashtag from a private channel became a public trend")
		}
	}

	var tagged struct {
		Posts []testPost `json:"posts"`
	}
	e.do(http.MethodGet, "/v1/feed/hashtags/hidden_tag", bob.Token, bob.ID, nil, http.StatusOK, &tagged)
	if len(tagged.Posts) != 0 {
		t.Fatalf("hashtag feed leaked private posts: %d", len(tagged.Posts))
	}
	e.do(http.MethodGet, "/v1/feed/hashtags/hidden_tag", alice.Token, alice.ID, nil, http.StatusOK, &tagged)
	if len(tagged.Posts) != 2 {
		t.Fatalf("admin should see both tagged posts, got %d", len(tagged.Posts))
	}
}

// The reason line is the whole promise of the ranking: a person can see why a
// post is in front of them. "Популярно в NEXUS" on a post with zero reactions
// is not an explanation, it is a decoration. Each branch is checked here
// without a database, because this is arithmetic, not SQL.
func TestRankPostsReasonTellsTheTruth(t *testing.T) {
	now := time.Date(2026, 12, 5, 18, 0, 0, 0, time.UTC)
	created := now.Add(-10 * time.Minute).Format(time.RFC3339)
	author := feedAuthor{ID: "u1", Username: "alice", DisplayName: "Alice"}
	empty := func() *feedViewer {
		return &feedViewer{FollowedUsers: map[string]bool{}, FollowedChans: map[string]bool{}}
	}

	base := feedPost{ID: "p1", Author: author, CreatedAt: created}

	cases := []struct {
		name   string
		post   feedPost
		viewer *feedViewer
		want   string
	}{
		{"no signals at all", base, empty(), "Свежий пост"},
		{"followed author", base, &feedViewer{FollowedUsers: map[string]bool{"u1": true}}, "Вы подписаны на @alice"},
		{"interest match", feedPost{ID: "p2", Author: author, CreatedAt: created, Topics: []string{"tech"}},
			&feedViewer{Interests: []string{"Tech"}}, "Ваша тема: tech"},
		{"real engagement", feedPost{ID: "p3", Author: author, CreatedAt: created, LikeCount: 20},
			empty(), "Популярно в NEXUS"},
		{"verified, no engagement", feedPost{ID: "p4", Author: feedAuthor{ID: "u2", Username: "bob", Verified: true}, CreatedAt: created},
			empty(), "Проверенный автор"},
		{"followed channel", feedPost{ID: "p5", Author: author, CreatedAt: created, Channel: &feedChannel{ID: "c1", Title: "Новости"}},
			&feedViewer{FollowedChans: map[string]bool{"c1": true}}, "Вы подписаны на «Новости»"},
	}

	for _, tc := range cases {
		got := rankPosts([]feedPost{tc.post}, tc.viewer, now)
		if len(got) != 1 {
			t.Fatalf("%s: expected one ranked post, got %d", tc.name, len(got))
		}
		if got[0].reason != tc.want {
			t.Errorf("%s: reason = %q, want %q", tc.name, got[0].reason, tc.want)
		}
	}
}

// A timestamp the parser cannot read must not become "just posted". The old
// fallback set created = now, which gave the row recency 1.0 and the top slot.
func TestRankPostsMalformedTimestampSinks(t *testing.T) {
	now := time.Date(2026, 12, 5, 18, 0, 0, 0, time.UTC)
	fresh := feedPost{ID: "fresh", Author: feedAuthor{ID: "u1"}, CreatedAt: now.Add(-time.Minute).Format(time.RFC3339)}
	broken := feedPost{ID: "broken", Author: feedAuthor{ID: "u2"}, CreatedAt: "not a timestamp"}

	got := rankPosts([]feedPost{broken, fresh}, &feedViewer{}, now)
	if got[0].post.ID != "fresh" {
		t.Fatalf("malformed timestamp outranked a fresh post: %s first", got[0].post.ID)
	}
	if got[0].reason != "Свежий пост" {
		t.Fatalf("unexpected reason for fresh post: %q", got[0].reason)
	}
}

// A single tick means "the server has it". A second tick has to mean "the
// other device has it", and it may only appear when that is true. This walks
// the whole path: send, sync, ack, read, and then what the sender sees.
func TestReadReceiptsReachTheSender(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alicereceipts"), "Alice")
	bob := e.feedDevice(e.register("bobreceipts"), "Bob")

	var chat struct {
		ID string `json:"id"`
	}
	e.do(http.MethodPost, "/v1/chats/direct", alice.Token, alice.ID,
		map[string]any{"peer_id": bob.Acc.UserID}, http.StatusOK, &chat)

	var sent struct {
		MessageID string `json:"message_id"`
		ChatSeq   int64  `json:"chat_seq"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", alice.Token, alice.ID, map[string]any{
		"client_msg_id": uuid.NewString(), "type": "mls_application",
		"payload": map[string]any{"ciphertext_hex": "AAAA"},
	}, http.StatusCreated, &sent)

	// Before anyone confirms anything, the sender must see zero, not "read".
	var chats []struct {
		ID               string `json:"id"`
		PeerReadSeq      int64  `json:"peer_read_seq"`
		PeerDeliveredSeq int64  `json:"peer_delivered_seq"`
	}
	e.do(http.MethodGet, "/v1/chats", alice.Token, alice.ID, nil, http.StatusOK, &chats)
	for _, c := range chats {
		if c.ID == chat.ID && (c.PeerReadSeq != 0 || c.PeerDeliveredSeq != 0) {
			t.Fatalf("invented a receipt before the peer did anything: %+v", c)
		}
	}

	// Bob's device picks the message up and acknowledges it: that is delivery.
	var sync struct {
		Events []struct {
			Seq     int64  `json:"seq"`
			Type    string `json:"type"`
			ChatID  string `json:"chat_id"`
			Payload struct {
				ChatSeq int64 `json:"chat_seq"`
			} `json:"payload"`
		} `json:"events"`
		HeadSeq int64 `json:"head_seq"`
	}
	e.do(http.MethodGet, "/v1/sync", bob.Token, bob.ID, nil, http.StatusOK, &sync)
	if len(sync.Events) == 0 {
		t.Fatal("bob received no events")
	}
	e.do(http.MethodPost, "/v1/sync/ack", bob.Token, bob.ID,
		map[string]any{"seq": sync.HeadSeq}, http.StatusOK, nil)

	// Delivery is its own event: the sender's second tick must appear when the
	// receiving device acknowledges, not only when the chat is opened.
	var aliceSync struct {
		Events []struct {
			Type   string `json:"type"`
			ChatID string `json:"chat_id"`
		} `json:"events"`
	}
	e.do(http.MethodGet, "/v1/sync", alice.Token, alice.ID, nil, http.StatusOK, &aliceSync)
	var deliveredEvent bool
	for _, ev := range aliceSync.Events {
		if ev.Type == "chat.delivered" && ev.ChatID == chat.ID {
			deliveredEvent = true
		}
	}
	if !deliveredEvent {
		t.Fatalf("no chat.delivered event after bob's ack: %+v", aliceSync.Events)
	}

	// Bob opens the chat: read.
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/read", bob.Token, bob.ID,
		map[string]any{"seq": sent.ChatSeq}, http.StatusOK, nil)

	e.do(http.MethodGet, "/v1/chats", alice.Token, alice.ID, nil, http.StatusOK, &chats)
	var found bool
	for _, c := range chats {
		if c.ID != chat.ID {
			continue
		}
		found = true
		if c.PeerDeliveredSeq < sent.ChatSeq {
			t.Errorf("delivered_seq = %d, want >= %d", c.PeerDeliveredSeq, sent.ChatSeq)
		}
		if c.PeerReadSeq < sent.ChatSeq {
			t.Errorf("read_seq = %d, want >= %d", c.PeerReadSeq, sent.ChatSeq)
		}
	}
	if !found {
		t.Fatal("chat missing from alice's list")
	}

	// And the event itself reaches Alice's device, so the ticks move without
	// a reload.
	e.do(http.MethodGet, "/v1/sync", alice.Token, alice.ID, nil, http.StatusOK, &sync)
	var readEvent bool
	for _, ev := range sync.Events {
		if ev.Type == "chat.read" && ev.ChatID == chat.ID {
			readEvent = true
		}
	}
	if !readEvent {
		t.Fatalf("no chat.read event for alice: %+v", sync.Events)
	}
}
