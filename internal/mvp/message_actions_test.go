package mvp

import (
	"net/http"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/nexusgram/nexus/internal/poc/delivery"
)

type messagePage struct {
	Messages []Message `json:"messages"`
	HasMore  bool      `json:"has_more"`
}

func seedDialog(t *testing.T) (*env, device, device, Chat) {
	t.Helper()
	e := newEnv(t)
	alice := e.login(e.register("alice"), delivery.NewULID(), "Alice")
	bob := e.login(e.register("bobby"), delivery.NewULID(), "Bob")
	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", alice.Token, alice.ID,
		map[string]any{"peer_id": bob.Acc.UserID}, http.StatusOK, &chat)
	return e, alice, bob, chat
}

func sendText(e *env, dev device, chatID, cipher string) Message {
	e.t.Helper()
	var res struct {
		MessageID string `json:"message_id"`
		ChatSeq   int64  `json:"chat_seq"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chatID+"/messages", dev.Token, dev.ID, map[string]any{
		"client_msg_id": uuid.NewString(),
		"type":          "mls_application",
		"payload":       map[string]any{"ciphertext_hex": cipher},
	}, http.StatusCreated, &res)
	return Message{ID: res.MessageID, ChatSeq: res.ChatSeq}
}

func TestEditMessageReplacesCiphertextAndTellsThePeer(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)
	sent := sendText(e, alice, chat.ID, "aa11")

	var edited Message
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID+"/messages/"+sent.ID, alice.Token, alice.ID,
		map[string]any{"payload": map[string]any{"ciphertext_hex": "bb22"}},
		http.StatusOK, &edited)
	if edited.EditedAt == "" {
		t.Fatal("edited_at is empty")
	}
	if got := string(edited.Payload); got != `{"ciphertext_hex": "bb22"}` && got != `{"ciphertext_hex":"bb22"}` {
		t.Fatalf("payload = %s", got)
	}

	var page messagePage
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, nil, http.StatusOK, &page)
	if len(page.Messages) != 1 || page.Messages[0].EditedAt == "" {
		t.Fatalf("peer does not see the edit: %+v", page.Messages)
	}

	// Only the author may rewrite the ciphertext.
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID+"/messages/"+sent.ID, bob.Token, bob.ID,
		map[string]any{"payload": map[string]any{"ciphertext_hex": "cc33"}},
		http.StatusForbidden, nil)

	// The edit is an event, not a silent database update: the peer's socket
	// must learn about it without reloading the chat.
	if n := countOutbox(t, e, bob.ID, "message.edited"); n != 1 {
		t.Fatalf("peer received %d message.edited events, want 1", n)
	}
}

func TestDeleteMessageIsATombstone(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)
	sent := sendText(e, alice, chat.ID, "aa11")

	e.do(http.MethodDelete, "/v1/chats/"+chat.ID+"/messages/"+sent.ID, bob.Token, bob.ID, nil,
		http.StatusForbidden, nil)
	e.do(http.MethodDelete, "/v1/chats/"+chat.ID+"/messages/"+sent.ID, alice.Token, alice.ID, nil,
		http.StatusNoContent, nil)

	var page messagePage
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, nil, http.StatusOK, &page)
	if len(page.Messages) != 1 || page.Messages[0].DeletedAt == "" {
		t.Fatalf("deleted message is not a tombstone: %+v", page.Messages)
	}
	if n := countOutbox(t, e, bob.ID, "message.deleted"); n != 1 {
		t.Fatalf("peer received %d message.deleted events, want 1", n)
	}

	// A deleted message cannot be edited back to life.
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID+"/messages/"+sent.ID, alice.Token, alice.ID,
		map[string]any{"payload": map[string]any{"ciphertext_hex": "ff"}},
		http.StatusConflict, nil)
}

func TestReactionsAreCountedPerPerson(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)
	sent := sendText(e, alice, chat.ID, "aa11")

	var out struct {
		Reactions []Reaction `json:"reactions"`
	}
	e.do(http.MethodPut, "/v1/chats/"+chat.ID+"/messages/"+sent.ID+"/reaction", bob.Token, bob.ID,
		map[string]any{"emoji": "❤️"}, http.StatusOK, &out)
	if len(out.Reactions) != 1 || out.Reactions[0].Count != 1 || !out.Reactions[0].Me {
		t.Fatalf("first reaction = %+v", out.Reactions)
	}

	var page messagePage
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/messages", alice.Token, alice.ID, nil, http.StatusOK, &page)
	if len(page.Messages) != 1 || len(page.Messages[0].Reactions) != 1 {
		t.Fatalf("author does not see the reaction: %+v", page.Messages)
	}
	chip := page.Messages[0].Reactions[0]
	if chip.Emoji != "❤️" || chip.Count != 1 || chip.Me {
		t.Fatalf("author chip = %+v", chip)
	}

	// Same person, new emoji: move, do not stack.
	e.do(http.MethodPut, "/v1/chats/"+chat.ID+"/messages/"+sent.ID+"/reaction", bob.Token, bob.ID,
		map[string]any{"emoji": "👍"}, http.StatusOK, &out)
	if len(out.Reactions) != 1 || out.Reactions[0].Emoji != "👍" {
		t.Fatalf("reaction did not move: %+v", out.Reactions)
	}

	// Removing is idempotent.
	e.do(http.MethodDelete, "/v1/chats/"+chat.ID+"/messages/"+sent.ID+"/reaction", bob.Token, bob.ID,
		nil, http.StatusOK, &out)
	if len(out.Reactions) != 0 {
		t.Fatalf("reaction survived delete: %+v", out.Reactions)
	}
	e.do(http.MethodDelete, "/v1/chats/"+chat.ID+"/messages/"+sent.ID+"/reaction", bob.Token, bob.ID,
		nil, http.StatusOK, &out)

	if n := countOutbox(t, e, alice.ID, "message.reaction"); n != 3 {
		t.Fatalf("author received %d reaction events, want 3", n)
	}
}

func TestReactionRejectsInvisibleText(t *testing.T) {
	e, _, bob, chat := seedDialog(t)
	sent := sendText(e, bob, chat.ID, "aa11")
	for _, bad := range []string{"", " ", "\n", "hello world"} {
		e.do(http.MethodPut, "/v1/chats/"+chat.ID+"/messages/"+sent.ID+"/reaction", bob.Token, bob.ID,
			map[string]any{"emoji": bad}, http.StatusBadRequest, nil)
	}
}

func TestChatPinAndMuteArePerMember(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)

	var updated Chat
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, alice.Token, alice.ID,
		map[string]any{"pinned": true}, http.StatusOK, &updated)
	if !updated.Pinned {
		t.Fatal("chat was not pinned")
	}
	until := time.Now().Add(8 * time.Hour).UTC().Format(time.RFC3339)
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, alice.Token, alice.ID,
		map[string]any{"muted_until": until}, http.StatusOK, &updated)
	if updated.MutedUntil == "" {
		t.Fatal("chat was not muted")
	}

	// Bob's copy of the same dialog is untouched.
	var bobChats []Chat
	e.do(http.MethodGet, "/v1/chats", bob.Token, bob.ID, nil, http.StatusOK, &bobChats)
	for _, c := range bobChats {
		if c.ID == chat.ID && (c.Pinned || c.MutedUntil != "") {
			t.Fatalf("alice's preferences leaked to bob: %+v", c)
		}
	}

	// Unpin and unmute. A fresh value: decoding into the old struct would keep
	// fields that the response omits because they are empty.
	var cleared Chat
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, alice.Token, alice.ID,
		map[string]any{"pinned": false, "muted_until": nil}, http.StatusOK, &cleared)
	if cleared.Pinned || cleared.MutedUntil != "" {
		t.Fatalf("preferences were not cleared: %+v", cleared)
	}
}

func countOutbox(t *testing.T, e *env, deviceID, eventType string) int {
	t.Helper()
	var n int
	if err := e.pool.QueryRow(t.Context(), `
		SELECT count(*) FROM device_outbox WHERE device_id = $1 AND type = $2`,
		deviceID, eventType).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestReplyMustPointIntoTheSameChat(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)
	root := sendText(e, alice, chat.ID, "aa11")

	// A second dialog gives us a message id that exists but belongs elsewhere.
	// It must be with a different person: CreateDirectChat is idempotent and
	// would hand back the same dialog for the same pair.
	carol := e.login(e.register("carol"), delivery.NewULID(), "Carol")
	var other Chat
	e.do(http.MethodPost, "/v1/chats/direct", alice.Token, alice.ID,
		map[string]any{"peer_id": carol.Acc.UserID}, http.StatusOK, &other)
	foreign := sendText(e, alice, other.ID, "bb22")

	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, map[string]any{
		"client_msg_id": uuid.NewString(),
		"type":          "mls_application",
		"payload":       map[string]any{"ciphertext_hex": "cc33"},
		"reply_to":      foreign.ID,
	}, http.StatusBadRequest, nil)

	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, map[string]any{
		"client_msg_id": uuid.NewString(),
		"type":          "mls_application",
		"payload":       map[string]any{"ciphertext_hex": "dd44"},
		"reply_to":      root.ID,
	}, http.StatusCreated, nil)

	var page messagePage
	e.do(http.MethodGet, "/v1/chats/"+chat.ID+"/messages", bob.Token, bob.ID, nil, http.StatusOK, &page)
	var quoted int
	for _, m := range page.Messages {
		if m.ReplyTo != nil && *m.ReplyTo == root.ID {
			quoted++
		}
	}
	if quoted != 1 {
		t.Fatalf("reply_to was not stored: %+v", page.Messages)
	}
}
