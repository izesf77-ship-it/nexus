package mvp

// Message delivery / unread audit for task-32.
//
// The server has three distinct states and they must not be conflated:
//
//	persisted  the message row and the per-device outbox rows committed together
//	delivered  a recipient device ACKed the outbox row; delivery_state advances
//	           and the sender gets chat.delivered
//	read       a recipient posted /v1/chats/{id}/read; read_state advances and
//	           the sender gets chat.read
//
// The tests below pin the parts that were wrong or untested:
//
//   - MLS bookkeeping (commit/proposal) is stored, ordered and fanned out like
//     any other envelope, but it is not a message: it must never contribute to
//     unread_count or become the last_message preview, in ListChats or in the
//     create/PATCH chat response (which returns the same Chat shape).
//   - read_state is monotonic and may never run ahead of the chat head. A
//     receipt for a message that does not exist must not clear future unread or
//     tell the other side that a message it never sent was read.

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

type sentEnvelope struct {
	MessageID string `json:"message_id"`
	ChatSeq   int64  `json:"chat_seq"`
}

func sendEnvelope(t *testing.T, e *env, dev device, chatID, typ string, payload any) sentEnvelope {
	t.Helper()
	var res sentEnvelope
	e.do(http.MethodPost, "/v1/chats/"+chatID+"/messages", dev.Token, dev.ID, map[string]any{
		"client_msg_id": uuid.NewString(), "type": typ, "payload": payload,
	}, http.StatusCreated, &res)
	return res
}

// chatFromList returns the caller's view of one chat from GET /v1/chats.
func chatFromList(t *testing.T, e *env, dev device, chatID string) Chat {
	t.Helper()
	var chats []Chat
	e.do(http.MethodGet, "/v1/chats", dev.Token, dev.ID, nil, http.StatusOK, &chats)
	for _, c := range chats {
		if c.ID == chatID {
			return c
		}
	}
	t.Fatalf("chat %s is missing from the list of device %s", chatID, dev.ID)
	return Chat{}
}

// readChat posts a read receipt and returns the marker the server stored.
func readChat(t *testing.T, e *env, dev device, chatID string, seq int64) int64 {
	t.Helper()
	var out struct {
		Status      string `json:"status"`
		LastReadSeq int64  `json:"last_read_seq"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chatID+"/read", dev.Token, dev.ID,
		map[string]any{"seq": seq}, http.StatusOK, &out)
	return out.LastReadSeq
}

// waitEvent blocks until the delivery socket produces one event of the wanted
// type for the wanted chat and returns the envelope.
func waitEvent(t *testing.T, conn *websocket.Conn, typ, chatID string) delivery.Envelope {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			t.Fatalf("delivery socket failed while waiting for %q: %v", typ, err)
		}
		var frame struct {
			Type  string             `json:"type"`
			Event *delivery.Envelope `json:"event"`
		}
		if err := json.Unmarshal(data, &frame); err != nil {
			continue
		}
		if frame.Type != "event" || frame.Event == nil || frame.Event.Type != typ {
			continue
		}
		if chatID != "" && frame.Event.ChatID != chatID {
			continue
		}
		return *frame.Event
	}
}

func TestUnreadCountSkipsMLSBookkeeping(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)

	// A commit and a proposal are MLS bookkeeping. They take chat_seq numbers
	// (the group needs one total order) but nobody "said" them. The first
	// direct-chat commit must come from the creator (see mls_commit.go); once
	// it exists, the other side may commit too, so both sides' bookkeeping is
	// still exercised here.
	_ = sendEnvelope(t, e, a1, chat.ID, "mls_commit", map[string]any{"commit": "AAAA", "welcome": ""})
	_ = sendEnvelope(t, e, b1, chat.ID, "mls_commit", map[string]any{"commit": "AAAA2", "welcome": ""})
	_ = sendEnvelope(t, e, b1, chat.ID, "mls_proposal", map[string]any{"proposal": "AAAA"})

	got := chatFromList(t, e, a1, chat.ID)
	if got.UnreadCount != 0 {
		t.Fatalf("unread after commit+proposal = %d, want 0: bookkeeping is not a message", got.UnreadCount)
	}
	if got.LastMessage != nil {
		t.Fatalf("last_message after commit+proposal = %+v, want nil", got.LastMessage)
	}

	// A real application envelope is a message: unread 1, preview is the text
	// envelope (the server never sees its plaintext).
	first := sendEnvelope(t, e, b1, chat.ID, "mls_application", map[string]any{"ciphertext_hex": "aa11"})
	got = chatFromList(t, e, a1, chat.ID)
	if got.UnreadCount != 1 {
		t.Fatalf("unread after one application message = %d, want 1", got.UnreadCount)
	}
	if got.LastMessage == nil || got.LastMessage.ID != first.MessageID || got.LastMessage.Type != "mls_application" {
		t.Fatalf("last_message = %+v, want the application envelope %s", got.LastMessage, first.MessageID)
	}

	// The create/PATCH Chat response is the same contract as the list entry: a
	// client applying it must not see the badge reset to zero.
	var patched Chat
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, a1.Token, a1.ID,
		map[string]any{"pinned": true}, http.StatusOK, &patched)
	if patched.UnreadCount != 1 {
		t.Fatalf("PATCH chat response unread = %d, want 1 (loadChat must not fake zero)", patched.UnreadCount)
	}

	if last := readChat(t, e, a1, chat.ID, first.ChatSeq); last != first.ChatSeq {
		t.Fatalf("read marker = %d, want %d", last, first.ChatSeq)
	}
	if got := chatFromList(t, e, a1, chat.ID); got.UnreadCount != 0 {
		t.Fatalf("unread after reading = %d, want 0", got.UnreadCount)
	}

	// A commit after the read neither resurrects unread nor replaces the
	// preview with a service envelope.
	_ = sendEnvelope(t, e, b1, chat.ID, "mls_commit", map[string]any{"commit": "BBBB"})
	got = chatFromList(t, e, a1, chat.ID)
	if got.UnreadCount != 0 {
		t.Fatalf("unread after post-read commit = %d, want 0", got.UnreadCount)
	}
	if got.LastMessage == nil || got.LastMessage.ID != first.MessageID {
		t.Fatalf("last_message after commit = %+v, want the application envelope %s", got.LastMessage, first.MessageID)
	}

	// And the next real message is unread again.
	second := sendEnvelope(t, e, b1, chat.ID, "mls_application", map[string]any{"ciphertext_hex": "bb22"})
	got = chatFromList(t, e, a1, chat.ID)
	if got.UnreadCount != 1 {
		t.Fatalf("unread after the next application message = %d, want 1", got.UnreadCount)
	}
	if got.LastMessage == nil || got.LastMessage.ChatSeq != second.ChatSeq {
		t.Fatalf("last_message = %+v, want chat_seq %d", got.LastMessage, second.ChatSeq)
	}
}

func TestReadCursorIsClampedAndMonotonic(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)

	m1 := sendEnvelope(t, e, b1, chat.ID, "mls_application", map[string]any{"ciphertext_hex": "aa11"})
	m2 := sendEnvelope(t, e, b1, chat.ID, "mls_application", map[string]any{"ciphertext_hex": "bb22"})

	// Reading up to the head is recorded as-is.
	if last := readChat(t, e, a1, chat.ID, m2.ChatSeq); last != m2.ChatSeq {
		t.Fatalf("read marker = %d, want %d", last, m2.ChatSeq)
	}
	// A late receipt for an older message must not move the marker backwards.
	if last := readChat(t, e, a1, chat.ID, m1.ChatSeq); last != m2.ChatSeq {
		t.Fatalf("stale receipt moved the marker to %d, want %d", last, m2.ChatSeq)
	}

	// A receipt for a message that does not exist is clamped to the chat head.
	// Before the clamp this wrote last_read_seq=1000002: the unread badge would
	// stay at zero forever and Bob would show a read tick for a message nobody
	// ever sent.
	if last := readChat(t, e, a1, chat.ID, m2.ChatSeq+1_000_000); last != m2.ChatSeq {
		t.Fatalf("phantom receipt stored %d, want the chat head %d", last, m2.ChatSeq)
	}
	var storedRead, storedDelivered int64
	if err := e.pool.QueryRow(t.Context(), `
		SELECT coalesce((SELECT last_read_seq FROM read_state WHERE user_id = $1 AND chat_id = $2), 0),
		       coalesce((SELECT delivered_seq FROM delivery_state WHERE user_id = $1 AND chat_id = $2), 0)`,
		alice.UserID, chat.ID).Scan(&storedRead, &storedDelivered); err != nil {
		t.Fatalf("marker query: %v", err)
	}
	if storedRead != m2.ChatSeq || storedDelivered != m2.ChatSeq {
		t.Fatalf("stored markers = read %d delivered %d, want %d/%d",
			storedRead, storedDelivered, m2.ChatSeq, m2.ChatSeq)
	}
	// Bob's ticks never claim a message that does not exist either.
	bobView := chatFromList(t, e, b1, chat.ID)
	if bobView.PeerReadSeq != m2.ChatSeq || bobView.PeerDeliveredSeq != m2.ChatSeq {
		t.Fatalf("peer ticks = read %d delivered %d, want %d/%d",
			bobView.PeerReadSeq, bobView.PeerDeliveredSeq, m2.ChatSeq, m2.ChatSeq)
	}

	// The bogus receipt did not swallow the future: the next message is unread.
	m3 := sendEnvelope(t, e, b1, chat.ID, "mls_application", map[string]any{"ciphertext_hex": "cc33"})
	if got := chatFromList(t, e, a1, chat.ID).UnreadCount; got != 1 {
		t.Fatalf("unread after the phantom receipt = %d, want 1 (the receipt must not clear future messages)", got)
	}

	// Reading the new head clears it, and the old receipt cannot regress it.
	if last := readChat(t, e, a1, chat.ID, m3.ChatSeq); last != m3.ChatSeq {
		t.Fatalf("read marker = %d, want %d", last, m3.ChatSeq)
	}
	if last := readChat(t, e, a1, chat.ID, m1.ChatSeq); last != m3.ChatSeq {
		t.Fatalf("late receipt moved the marker to %d, want %d", last, m3.ChatSeq)
	}
	if got := chatFromList(t, e, a1, chat.ID).UnreadCount; got != 0 {
		t.Fatalf("unread after reading the head = %d, want 0", got)
	}
}

// TestDeliveryStatesAreDistinct walks the persisted -> delivered -> read path
// with two devices on each side. A message is persisted when the send commits,
// delivered only when a recipient DEVICE acknowledges the outbox row, and read
// only when the recipient posts a read receipt. The sender must never see a
// tick earlier than that, and a repeated ACK must not tell her twice.
func TestDeliveryStatesAreDistinct(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	a2 := e.login(alice, newULID(), "Alice iPad")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	b2 := e.login(bob, newULID(), "Bob iPad")
	chat := e.createDirectChat(t, a1, bob.UserID)

	a2WS := dialCallSocket(t, e, a2) // the sender's second device watches receipts
	b1WS := dialCallSocket(t, e, b1) // the recipient device that acknowledges
	b2WS := dialCallSocket(t, e, b2) // a second recipient device, left silent

	sent := sendEnvelope(t, e, a1, chat.ID, "mls_application", map[string]any{"ciphertext_hex": "aa11"})

	// Both of Bob's devices are handed message.new. That is still only
	// "persisted": neither device has confirmed it to the server yet.
	b1Env := waitEvent(t, b1WS, "message.new", chat.ID)
	b2Env := waitEvent(t, b2WS, "message.new", chat.ID)
	for _, env := range []delivery.Envelope{b1Env, b2Env} {
		var msg delivery.MessagePayload
		if err := json.Unmarshal(env.Payload, &msg); err != nil {
			t.Fatalf("message.new payload: %v", err)
		}
		if msg.MessageID != sent.MessageID || msg.ChatSeq != sent.ChatSeq {
			t.Fatalf("message.new = %+v, want message %s seq %d", msg, sent.MessageID, sent.ChatSeq)
		}
	}
	if before := chatFromList(t, e, a1, chat.ID); before.PeerDeliveredSeq != 0 || before.PeerReadSeq != 0 {
		t.Fatalf("ticks before any recipient confirmation: %+v", before)
	}

	// One device acknowledging is enough for the user-level "delivered" state.
	// The socket ACK writes delivery_state and queues chat.delivered atomically,
	// so the sender's second device learns without a reload.
	if err := b1WS.Write(context.Background(), websocket.MessageText,
		[]byte(fmt.Sprintf(`{"type":"ack","seq":%d}`, b1Env.Seq))); err != nil {
		t.Fatalf("ack write: %v", err)
	}
	deliveredEvent := waitEvent(t, a2WS, "chat.delivered", chat.ID)
	var delivered struct {
		UserID string `json:"user_id"`
		Seq    int64  `json:"seq"`
	}
	if err := json.Unmarshal(deliveredEvent.Payload, &delivered); err != nil {
		t.Fatalf("chat.delivered payload: %v", err)
	}
	if delivered.UserID != bob.UserID || delivered.Seq != sent.ChatSeq {
		t.Fatalf("chat.delivered = %+v, want user %s seq %d", delivered, bob.UserID, sent.ChatSeq)
	}
	afterDelivered := chatFromList(t, e, a1, chat.ID)
	if afterDelivered.PeerDeliveredSeq != sent.ChatSeq {
		t.Fatalf("delivered tick = %d, want %d", afterDelivered.PeerDeliveredSeq, sent.ChatSeq)
	}
	if afterDelivered.PeerReadSeq != 0 {
		t.Fatalf("read tick = %d before Bob read anything, want 0", afterDelivered.PeerReadSeq)
	}

	// Read is a separate state, posted by a device that is not the one that
	// ACKed — the marker is per user, so it moves for both.
	if got := readChat(t, e, b2, chat.ID, sent.ChatSeq); got != sent.ChatSeq {
		t.Fatalf("read marker = %d, want %d", got, sent.ChatSeq)
	}
	readEvent := waitEvent(t, a2WS, "chat.read", chat.ID)
	var read struct {
		UserID string `json:"user_id"`
		Seq    int64  `json:"seq"`
	}
	if err := json.Unmarshal(readEvent.Payload, &read); err != nil {
		t.Fatalf("chat.read payload: %v", err)
	}
	if read.UserID != bob.UserID || read.Seq != sent.ChatSeq {
		t.Fatalf("chat.read = %+v, want user %s seq %d", read, bob.UserID, sent.ChatSeq)
	}
	afterRead := chatFromList(t, e, a1, chat.ID)
	if afterRead.PeerReadSeq != sent.ChatSeq || afterRead.PeerDeliveredSeq != sent.ChatSeq {
		t.Fatalf("ticks after read = read %d delivered %d, want %d/%d",
			afterRead.PeerReadSeq, afterRead.PeerDeliveredSeq, sent.ChatSeq, sent.ChatSeq)
	}

	// A repeated ACK is not a second delivery: no extra chat.delivered for the
	// sender, so the client cannot draw a receipt twice.
	receipts := func() int {
		return countScalar(t, e,
			`SELECT count(*) FROM device_outbox WHERE device_id = $1 AND type = 'chat.delivered'`, a2.ID)
	}
	beforeReplay := receipts()
	if err := b1WS.Write(context.Background(), websocket.MessageText,
		[]byte(fmt.Sprintf(`{"type":"ack","seq":%d}`, b1Env.Seq))); err != nil {
		t.Fatalf("repeated ack: %v", err)
	}
	time.Sleep(250 * time.Millisecond)
	if after := receipts(); after != beforeReplay {
		t.Fatalf("repeated ACK added %d chat.delivered events, want the count to stay %d",
			after-beforeReplay, beforeReplay)
	}
}
