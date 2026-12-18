package mvp

import (
	"context"
	"net/http"
	"strings"
	"testing"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

type memberPage struct {
	Data []ChatMember `json:"data"`
}

func seedGroup(t *testing.T) (*env, device, device, device, Chat) {
	t.Helper()
	e := newEnv(t)
	alice := e.login(e.register("alice"), delivery.NewULID(), "Alice")
	bob := e.login(e.register("bobby"), delivery.NewULID(), "Bob")
	carol := e.login(e.register("carolyn"), delivery.NewULID(), "Carol")
	var chat Chat
	e.do(http.MethodPost, "/v1/chats/group", alice.Token, alice.ID, map[string]any{
		"title":      "Пятница",
		"member_ids": []string{bob.Acc.UserID, carol.Acc.UserID},
	}, http.StatusCreated, &chat)
	return e, alice, bob, carol, chat
}

func TestCreateGroupPutsEverybodyOnTheRoster(t *testing.T) {
	e, alice, bob, carol, chat := seedGroup(t)

	if chat.Type != "group" {
		t.Fatalf("type = %q, want group", chat.Type)
	}
	if chat.Title != "Пятница" {
		t.Fatalf("title = %q", chat.Title)
	}
	if chat.MemberCount != 3 {
		t.Fatalf("member_count = %d, want 3", chat.MemberCount)
	}
	if chat.MyRole != "owner" {
		t.Fatalf("my_role = %q, want owner", chat.MyRole)
	}

	var page memberPage
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/members", bob.Token, bob.ID, nil, http.StatusOK, &page)
	if len(page.Data) != 3 {
		t.Fatalf("members = %d, want 3", len(page.Data))
	}
	roles := map[string]string{}
	devices := map[string]int{}
	for _, m := range page.Data {
		roles[m.UserID] = m.Role
		devices[m.UserID] = len(m.DeviceIDs)
	}
	if roles[alice.Acc.UserID] != "owner" {
		t.Fatalf("alice role = %q", roles[alice.Acc.UserID])
	}
	if roles[carol.Acc.UserID] != "member" {
		t.Fatalf("carol role = %q", roles[carol.Acc.UserID])
	}
	// Device ids are what a client maps to MLS leaves before removing somebody.
	if devices[bob.Acc.UserID] == 0 {
		t.Fatal("bob has no device ids; removal would be impossible")
	}

	// The same group must look the same to a member, minus the owner role.
	var list []Chat
	e.do(http.MethodGet, "/v1/chats", carol.Token, carol.ID, nil, http.StatusOK, &list)
	var seen *Chat
	for i := range list {
		if list[i].ID == chat.ID {
			seen = &list[i]
		}
	}
	if seen == nil || seen.MemberCount != 3 || seen.MyRole != "member" {
		t.Fatalf("carol's view = %+v", seen)
	}
}

func TestOnlyTheOwnerAddsAndRenames(t *testing.T) {
	e, alice, bob, _, chat := seedGroup(t)
	dave := e.login(e.register("davey"), delivery.NewULID(), "Dave")

	// A plain member cannot pull somebody in.
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/members", bob.Token, bob.ID, map[string]any{
		"user_id": dave.Acc.UserID, "commit": "AAAA", "welcome": "BBBB",
	}, http.StatusForbidden, nil)

	var updated Chat
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/members", alice.Token, alice.ID, map[string]any{
		"user_id": dave.Acc.UserID, "commit": "AAAA", "welcome": "BBBB",
	}, http.StatusOK, &updated)
	if updated.MemberCount != 4 {
		t.Fatalf("member_count = %d, want 4", updated.MemberCount)
	}

	// Adding the same person twice is a conflict, not a silent second leaf.
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/members", alice.Token, alice.ID, map[string]any{
		"user_id": dave.Acc.UserID,
	}, http.StatusConflict, nil)

	var renamed Chat
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, alice.Token, alice.ID,
		map[string]any{"title": "Суббота"}, http.StatusOK, &renamed)
	if renamed.Title != "Суббота" {
		t.Fatalf("title = %q", renamed.Title)
	}
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, bob.Token, bob.ID,
		map[string]any{"title": "Захват"}, http.StatusForbidden, nil)

	// Pin and mute stay personal, so a member may still change them.
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, bob.Token, bob.ID,
		map[string]any{"pinned": true}, http.StatusOK, nil)
}

func TestRemovedMemberLosesTheChat(t *testing.T) {
	e, alice, bob, _, chat := seedGroup(t)

	// Bob can read before the removal, so the check below is about the removal
	// and not about a chat he never had.
	var before messagePage
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, nil, http.StatusOK, &before)

	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/members/"+bob.Acc.UserID+"/remove",
		alice.Token, alice.ID, map[string]any{"commit": "AAAA"}, http.StatusNoContent, nil)

	// Reading, writing and even listing the roster must now be closed.
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, nil, http.StatusForbidden, nil)
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/members", bob.Token, bob.ID, nil, http.StatusForbidden, nil)
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, map[string]any{
		"client_msg_id": "018f0000-0000-7000-8000-000000000001",
		"type":          "mls_application",
		"payload":       map[string]any{"ciphertext_hex": "aa"},
	}, http.StatusForbidden, nil)
}

func TestLeavingHandsTheGroupOver(t *testing.T) {
	e, alice, bob, carol, chat := seedGroup(t)

	e.do(http.MethodDelete, "/v1/chats/"+chat.ID, bob.Token, bob.ID, nil, http.StatusNoContent, nil)
	var list []Chat
	e.do(http.MethodGet, "/v1/chats", bob.Token, bob.ID, nil, http.StatusOK, &list)
	for _, c := range list {
		if c.ID == chat.ID {
			t.Fatal("the group is still in the list after leaving")
		}
	}

	// The owner leaves last: carol must inherit, otherwise nobody could ever
	// rename the group again.
	e.do(http.MethodDelete, "/v1/chats/"+chat.ID, alice.Token, alice.ID, nil, http.StatusNoContent, nil)
	var page memberPage
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/members", carol.Token, carol.ID, nil, http.StatusOK, &page)
	if len(page.Data) != 1 || page.Data[0].Role != "owner" {
		t.Fatalf("heir = %+v", page.Data)
	}
}

func TestDeletingADirectChatHidesItOnlyForTheCaller(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)

	e.do(http.MethodDelete, "/v1/chats/"+chat.ID, alice.Token, alice.ID, nil, http.StatusNoContent, nil)

	// The list also holds the official NEXUS chat, so the check is about this
	// one id, not about the length.
	has := func(dev device) bool {
		var list []Chat
		e.do(http.MethodGet, "/v1/chats", dev.Token, dev.ID, nil, http.StatusOK, &list)
		for _, c := range list {
			if c.ID == chat.ID {
				return true
			}
		}
		return false
	}
	if has(alice) {
		t.Fatal("alice still sees the chat she deleted")
	}
	if !has(bob) {
		t.Fatal("bob lost the chat too")
	}

	// Writing again starts a fresh conversation instead of reviving the old
	// one, because the old one is no longer a two-person chat.
	var again Chat
	e.do(http.MethodPost, "/v1/chats/direct", alice.Token, alice.ID,
		map[string]any{"peer_id": bob.Acc.UserID}, http.StatusOK, &again)
	if again.ID == chat.ID {
		t.Fatal("the deleted chat came back with the same id")
	}
}

func TestGroupTitleRules(t *testing.T) {
	e, alice, _, _, _ := seedGroup(t)

	e.do(http.MethodPost, "/v1/chats/group", alice.Token, alice.ID,
		map[string]any{"title": "   "}, http.StatusBadRequest, nil)
	e.do(http.MethodPost, "/v1/chats/group", alice.Token, alice.ID,
		map[string]any{"title": strings.Repeat("я", 65)}, http.StatusBadRequest, nil)

	// A group with no invitees is allowed: people add others later.
	var solo Chat
	e.do(http.MethodPost, "/v1/chats/group", alice.Token, alice.ID,
		map[string]any{"title": "Один"}, http.StatusCreated, &solo)
	if solo.MemberCount != 1 {
		t.Fatalf("member_count = %d, want 1", solo.MemberCount)
	}
}

func TestDirectChatCannotBecomeAGroup(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)

	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/members", alice.Token, alice.ID,
		map[string]any{"user_id": bob.Acc.UserID}, http.StatusBadRequest, nil)
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, alice.Token, alice.ID,
		map[string]any{"title": "Не группа"}, http.StatusBadRequest, nil)
}

func TestSavedMessagesAndMyChannels(t *testing.T) {
	e := newEnv(t)
	a := e.feedDevice(e.register("personal"), "Alice")
	b := e.feedDevice(e.register("otheruser"), "Bob")
	var initial []Chat
	e.do("GET", "/v1/chats", a.Token, a.ID, nil, 200, &initial)
	if len(initial) == 0 || !initial[0].Saved || initial[0].CreatedBy != a.Acc.UserID {
		t.Fatal("missing initial saved chat")
	}
	var chat, again, other Chat
	for _, v := range []struct {
		u      device
		result *Chat
	}{{a, &chat}, {a, &again}, {b, &other}} {
		e.do("POST", "/v1/chats/saved", v.u.Token, v.u.ID, map[string]any{}, 200, v.result)
	}
	if !chat.Saved || initial[0].ID != chat.ID || chat.ID != again.ID || chat.ID == other.ID || chat.MemberCount != 1 || chat.MyRole != "owner" {
		t.Fatalf("saved chat: %+v", chat)
	}
	path := "/v1/chats/" + chat.ID
	e.do("POST", path+"/members", a.Token, a.ID, map[string]any{"user_id": b.Acc.UserID}, 403, nil)
	e.do("DELETE", path, a.Token, a.ID, nil, 403, nil)
	e.do("POST", path+"/members/"+a.Acc.UserID+"/remove", a.Token, a.ID, nil, 403, nil)
	e.do("GET", path+"/members", b.Token, b.ID, nil, 403, nil)
	var list []Chat
	e.do("GET", "/v1/chats", a.Token, a.ID, nil, 200, &list)
	found := false
	for _, row := range list {
		if row.ID == chat.ID && row.Saved {
			found = true
		}
	}
	if !found {
		t.Fatal("missing saved chat")
	}
	var created struct{ ID string }
	e.do("POST", "/v1/feed/channels", a.Token, a.ID, map[string]any{"handle": "personalnews", "title": "Новости", "private": true}, 201, &created)
	var mine, theirs []struct {
		ID      string
		Private bool
	}
	e.do("GET", "/v1/feed/my-channels", a.Token, a.ID, nil, 200, &mine)
	e.do("GET", "/v1/feed/my-channels", b.Token, b.ID, nil, 200, &theirs)
	if len(mine) != 1 || mine[0].ID != created.ID || !mine[0].Private || len(theirs) != 0 {
		t.Fatal("channel ownership mismatch")
	}
}

func TestChannelDirectoryFollowsAndUnfollows(t *testing.T) {
	e := newEnv(t)
	a := e.feedDevice(e.register("ownernotes"), "Alice")
	b := e.feedDevice(e.register("readernotes"), "Bob")
	var channel struct{ ID string }
	e.do("POST", "/v1/feed/channels", a.Token, a.ID, map[string]any{"handle": "interesting", "title": "Новости"}, 201, &channel)
	var found struct{ Channels []struct{ ID string } }
	e.do("GET", "/v1/feed/search?q=interesting&kind=channels", b.Token, b.ID, nil, 200, &found)
	if len(found.Channels) != 1 || found.Channels[0].ID != channel.ID {
		t.Fatal("public channel not found")
	}
	path := "/v1/feed/channels/" + channel.ID + "/follow"
	for _, step := range []struct {
		method string
		count  int
	}{{"POST", 1}, {"POST", 1}, {"DELETE", 0}} {
		e.do(step.method, path, b.Token, b.ID, nil, 200, nil)
		var list []struct{ ID string }
		e.do("GET", "/v1/feed/my-channels", b.Token, b.ID, nil, 200, &list)
		if len(list) != step.count || (len(list) > 0 && list[0].ID != channel.ID) {
			t.Fatalf("subscriptions after %s: %+v", step.method, list)
		}
	}
}

func TestSavedHistorySecondDevice(t *testing.T) {
	e := newEnv(t)
	account := e.register("notebook")
	first := e.login(account, delivery.NewULID(), "Phone")
	second := e.login(account, delivery.NewULID(), "Tablet")
	var chat, other Chat
	e.do("POST", "/v1/chats/saved", first.Token, first.ID, map[string]any{}, 200, &chat)
	e.do("POST", "/v1/chats/saved", second.Token, second.ID, map[string]any{}, 200, &other)
	if chat.ID != other.ID || !other.Saved {
		t.Fatal("different notebooks for account devices")
	}
	path := "/v1/chats/" + chat.ID + "/messages"
	const envelope = "4e585356303100112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
	e.do("POST", path, first.Token, first.ID, map[string]any{
		"client_msg_id": "425d7170-4b9b-44c1-8c37-73239d3eb31e", "type": "mls_application",
		"payload": map[string]string{"ciphertext_hex": envelope},
	}, 201, nil)
	var page struct {
		Messages []struct {
			Payload map[string]string `json:"payload"`
		} `json:"messages"`
	}
	e.do("GET", path, second.Token, second.ID, nil, 200, &page)
	if len(page.Messages) != 1 || page.Messages[0].Payload["ciphertext_hex"] != envelope {
		t.Fatal("second device did not receive the stored ciphertext")
	}
}

func TestSavedRegistrationAndUpgrade(t *testing.T) {
	e := newEnv(t)
	a := e.feedDevice(e.register("legacyaccount"), "Alice")
	ctx := context.Background()
	var first string
	if err := e.pool.QueryRow(ctx, `SELECT id FROM chats WHERE saved AND created_by=$1`, a.Acc.UserID).Scan(&first); err != nil {
		t.Fatal(err)
	}
	// Model a pre-0023 account, before it has any messages.
	if _, err := e.pool.Exec(ctx, `DELETE FROM chat_members WHERE chat_id=$1`, first); err != nil {
		t.Fatal(err)
	}
	if _, err := e.pool.Exec(ctx, `DELETE FROM chats WHERE id=$1`, first); err != nil {
		t.Fatal(err)
	}
	var rows []Chat
	e.do("GET", "/v1/chats", a.Token, a.ID, nil, 200, &rows)
	if len(rows) == 0 || !rows[0].Saved || rows[0].ID == first {
		t.Fatal("missing upgraded notebook")
	}
	id := rows[0].ID
	rows = nil // Decode omitted optional flags into fresh values.
	if _, err := e.pool.Exec(ctx, `UPDATE chat_members SET pinned_at=NULL WHERE chat_id=$1`, id); err != nil {
		t.Fatal(err)
	}
	e.do("GET", "/v1/chats", a.Token, a.ID, nil, 200, &rows)
	if len(rows) == 0 || rows[0].ID != id || rows[0].Pinned {
		t.Fatal("unpin changed saved identity or order")
	}
}

func TestChannelInvitationLifecycle(t *testing.T) {
	e := newEnv(t)
	a := e.feedDevice(e.register("inviteowner"), "Alice")
	b := e.feedDevice(e.register("invited"), "Bob")
	c := e.feedDevice(e.register("anotherreader"), "Charlie")
	var ch struct{ ID, Title string }
	e.do("POST", "/v1/feed/channels", a.Token, a.ID, map[string]any{"handle": "privateclub", "title": "Club", "private": true}, 201, &ch)
	path := "/v1/feed/channels/" + ch.ID
	e.do("GET", path, b.Token, b.ID, nil, 404, nil)
	e.do("POST", path+"/invite", b.Token, b.ID, nil, 403, nil)
	e.do("PATCH", path, b.Token, b.ID, map[string]any{"title": "Another"}, 403, nil)
	e.do("PATCH", path, a.Token, a.ID, map[string]any{"title": "Another", "description": strings.Repeat("X", 513)}, 400, nil)
	e.do("GET", path, a.Token, a.ID, nil, 200, &ch)
	if ch.Title != "Club" {
		t.Fatal("partial channel update")
	}
	makeInvite := func() string {
		var code struct{ Code string }
		e.do("POST", path+"/invite", a.Token, a.ID, nil, 201, &code)
		if len(code.Code) != 32 {
			t.Fatal("missing code")
		}
		return code.Code
	}
	join := func(user device, code string, status int) {
		e.do("POST", "/v1/feed/channel-invites/join", user.Token, user.ID, map[string]any{"code": code}, status, nil)
	}
	old := makeInvite()
	e.do("DELETE", path+"/invite", a.Token, a.ID, nil, 204, nil)
	join(b, old, 404)
	expired := makeInvite()
	if _, err := e.pool.Exec(context.Background(), `UPDATE feed_channel_invites SET expires_at=now()-interval '1 second' WHERE channel_id=$1`, ch.ID); err != nil {
		t.Fatal(err)
	}
	join(b, expired, 404)
	stale := makeInvite()
	current := makeInvite()
	join(b, stale, 404)
	join(b, current, 200)
	join(c, current, 404)
	e.do("GET", path, b.Token, b.ID, nil, 200, nil)
	e.do("DELETE", path+"/follow", b.Token, b.ID, nil, 200, nil)
	e.do("GET", path, b.Token, b.ID, nil, 404, nil)
	current = makeInvite()
	for _, private := range []bool{false, true} {
		e.do("PATCH", path, a.Token, a.ID, map[string]any{"private": private}, 200, nil)
	}
	join(c, current, 404)
}
