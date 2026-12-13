package mvp

// Recipient-specific call identity.
//
// A call event used to be marshalled ONCE, with Call.Peer computed relative to
// the account that caused the transition (the initiator on invite, the callee
// on accept, ...), and that single blob was queued for every device of the
// chat. The callee therefore received its own profile as "peer". These tests
// drive the real HTTP server and the real sequenced outbox with two accounts,
// two devices each, and assert the peer id on every event type per device:
//
//	A calls B:  A1/A2 see B, B1/B2 see A
//	B accepts:  A1/A2 see B, B2 sees A
//	B rejects:  A1/A2 see B, B1 sees A
//	A cancels:  A2 sees B, B1/B2 see A
//	A ends:     A2 sees B, B1/B2 see A
//	B ends:     A1/A2 see B, B1 sees A
//	timeout:    A2 sees B, B1/B2 see A (server-generated, actor empty)
//
// The HTTP responses (create, replay, accept/reject/cancel/end, GET, history)
// are asserted too: they must be viewer-relative, not actor-relative.

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/push"
)

// waitCallSignalFor is waitCallSignal restricted to one call id. A device
// socket replays the whole backlog (invites from earlier calls included), so
// matching on the event type alone would let a stale invite satisfy the next
// assertion.
func waitCallSignalFor(t *testing.T, conn *websocket.Conn, want, callID string) map[string]any {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			t.Fatalf("delivery socket failed while waiting for %q of %s: %v", want, callID, err)
		}
		var frame struct {
			Type  string `json:"type"`
			Event *struct {
				Type    string          `json:"type"`
				ChatID  string          `json:"chat_id"`
				Payload json.RawMessage `json:"payload"`
			} `json:"event"`
		}
		if err := json.Unmarshal(data, &frame); err != nil {
			continue
		}
		if frame.Type != "event" || frame.Event == nil || frame.Event.Type != want {
			continue
		}
		if frame.Event.ChatID == "" {
			t.Fatalf("%s event has no chat_id", want)
		}
		var payload map[string]any
		if err := json.Unmarshal(frame.Event.Payload, &payload); err != nil {
			t.Fatalf("%s payload is not JSON: %v", want, err)
		}
		if callID != "" && payload["call_id"] != callID {
			continue
		}
		return payload
	}
}

// assertEventPeer checks the two things the old fan-out got wrong: the peer in
// the durable event is relative to the receiving device's own account, and the
// actor/initiator still name the people who caused the transition.
func assertEventPeer(t *testing.T, label string, payload map[string]any, wantPeer, wantInitiator, wantActor string) {
	t.Helper()
	peer, ok := payload["peer"].(map[string]any)
	if !ok {
		t.Fatalf("%s: payload has no peer object: %v", label, payload)
	}
	if got := peer["id"]; got != wantPeer {
		t.Fatalf("%s: peer.id = %v, want %s (payload %v)", label, got, wantPeer, payload)
	}
	if got := payload["initiator_id"]; got != wantInitiator {
		t.Fatalf("%s: initiator_id = %v, want %s", label, got, wantInitiator)
	}
	if got, has := payload["actor_id"]; !has || got != wantActor {
		t.Fatalf("%s: actor_id = %v (present=%v), want %q", label, got, has, wantActor)
	}
	// Durable events must never carry join credentials.
	if _, leaked := payload["livekit"]; leaked {
		t.Fatalf("%s: call event leaked LiveKit credentials", label)
	}
}

func assertPeer(t *testing.T, label string, call Call, wantUserID string) {
	t.Helper()
	if call.Peer == nil {
		t.Fatalf("%s: response has no peer", label)
	}
	if call.Peer.ID != wantUserID {
		t.Fatalf("%s: peer.id = %s, want %s", label, call.Peer.ID, wantUserID)
	}
}

// historyCall returns one call from the viewer's history by id.
func historyCall(t *testing.T, e *env, dev device, callID string) Call {
	t.Helper()
	var history struct {
		Calls []Call `json:"calls"`
	}
	e.do(http.MethodGet, "/v1/calls/history", dev.Token, dev.ID, nil, http.StatusOK, &history)
	for _, c := range history.Calls {
		if c.ID == callID {
			return c
		}
	}
	t.Fatalf("call %s is missing from the history of device %s", callID, dev.ID)
	return Call{}
}

func TestCallPeerIsRecipientRelative(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	a2 := e.login(alice, delivery.NewULID(), "Alice iPad")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	b2 := e.login(bob, delivery.NewULID(), "Bob iPad")
	chat := e.createDirectChat(t, a1, bob.UserID)
	setLiveKitTestEnv(t)

	// All four devices listen before anything happens, like four running apps.
	// The acting device learns the outcome from its HTTP response; its other
	// devices and the other account learn it from the sequenced socket.
	a1WS := dialCallSocket(t, e, a1)
	a2WS := dialCallSocket(t, e, a2)
	b1WS := dialCallSocket(t, e, b1)
	b2WS := dialCallSocket(t, e, b2)

	// --- call.invite: A calls B -------------------------------------------
	created := callCreate(t, e, a1, chat.ID, "audio", "peer-invite", http.StatusCreated)
	assertPeer(t, "create response (A1)", created.Call, bob.UserID)

	assertEventPeer(t, "invite -> A2", waitCallSignalFor(t, a2WS, callEventInvite, created.ID),
		bob.UserID, alice.UserID, alice.UserID)
	assertEventPeer(t, "invite -> B1", waitCallSignalFor(t, b1WS, callEventInvite, created.ID),
		alice.UserID, alice.UserID, alice.UserID)
	assertEventPeer(t, "invite -> B2", waitCallSignalFor(t, b2WS, callEventInvite, created.ID),
		alice.UserID, alice.UserID, alice.UserID)
	// The acting device must not get a durable duplicate of its own invite.
	if n := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE device_id = $1 AND type = 'call.invite'`, a1.ID); n != 0 {
		t.Fatalf("acting device received %d durable invites, want 0", n)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE device_id = $1 AND type = 'call.invite'`, a2.ID); n != 1 {
		t.Fatalf("second caller device received %d durable invites, want 1", n)
	}

	// A create retry from ANY device of the same account is idempotent, and its
	// HTTP body is relative to the viewer's account (the caller still sees B).
	replay := callCreate(t, e, a2, chat.ID, "audio", "peer-invite", http.StatusOK)
	if !replay.Duplicate || replay.ID != created.ID {
		t.Fatalf("replay = %+v", replay)
	}
	assertPeer(t, "replay response (A2)", replay.Call, bob.UserID)
	if n := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE type = 'call.invite'`); n != 3 {
		t.Fatalf("durable invites after replay = %d, want 3 (A2 + two B devices)", n)
	}

	// --- call.accept: B1 answers; every other device sees its own peer -----
	accepted := callAction(t, e, b1, created.ID, "accept", nil, http.StatusOK)
	assertPeer(t, "accept response (B1)", accepted, alice.UserID)
	assertEventPeer(t, "accept -> A1", waitCallSignalFor(t, a1WS, callEventAccept, created.ID),
		bob.UserID, alice.UserID, bob.UserID)
	assertEventPeer(t, "accept -> A2", waitCallSignalFor(t, a2WS, callEventAccept, created.ID),
		bob.UserID, alice.UserID, bob.UserID)
	assertEventPeer(t, "accept -> B2", waitCallSignalFor(t, b2WS, callEventAccept, created.ID),
		alice.UserID, alice.UserID, bob.UserID)

	// HTTP reads: the peer is the other person relative to the caller.
	assertPeer(t, "GET call (A1)", getCall(t, e, a1, created.ID, http.StatusOK), bob.UserID)
	assertPeer(t, "GET call (A2)", getCall(t, e, a2, created.ID, http.StatusOK), bob.UserID)
	assertPeer(t, "GET call (B1)", getCall(t, e, b1, created.ID, http.StatusOK), alice.UserID)
	assertPeer(t, "history (A1)", historyCall(t, e, a1, created.ID), bob.UserID)
	assertPeer(t, "history (B1)", historyCall(t, e, b1, created.ID), alice.UserID)

	// --- call.end sent by the caller --------------------------------------
	ended := callAction(t, e, a1, created.ID, "end", nil, http.StatusOK)
	assertPeer(t, "end response (A1)", ended, bob.UserID)
	assertEventPeer(t, "end -> A2", waitCallSignalFor(t, a2WS, callEventEnd, created.ID),
		bob.UserID, alice.UserID, alice.UserID)
	assertEventPeer(t, "end -> B1", waitCallSignalFor(t, b1WS, callEventEnd, created.ID),
		alice.UserID, alice.UserID, alice.UserID)
	assertEventPeer(t, "end -> B2", waitCallSignalFor(t, b2WS, callEventEnd, created.ID),
		alice.UserID, alice.UserID, alice.UserID)

	// --- call.reject: B2 declines -----------------------------------------
	rejectedCall := callCreate(t, e, a1, chat.ID, "audio", "peer-reject", http.StatusCreated)
	_ = waitCallSignalFor(t, a2WS, callEventInvite, rejectedCall.ID)
	_ = waitCallSignalFor(t, b1WS, callEventInvite, rejectedCall.ID)
	_ = waitCallSignalFor(t, b2WS, callEventInvite, rejectedCall.ID)
	rejected := callAction(t, e, b2, rejectedCall.ID, "reject", nil, http.StatusOK)
	assertPeer(t, "reject response (B2)", rejected, alice.UserID)
	assertEventPeer(t, "reject -> A1", waitCallSignalFor(t, a1WS, callEventReject, rejectedCall.ID),
		bob.UserID, alice.UserID, bob.UserID)
	assertEventPeer(t, "reject -> A2", waitCallSignalFor(t, a2WS, callEventReject, rejectedCall.ID),
		bob.UserID, alice.UserID, bob.UserID)
	assertEventPeer(t, "reject -> B1", waitCallSignalFor(t, b1WS, callEventReject, rejectedCall.ID),
		alice.UserID, alice.UserID, bob.UserID)

	// --- call.cancel: A withdraws -----------------------------------------
	cancelledCall := callCreate(t, e, a1, chat.ID, "video", "peer-cancel", http.StatusCreated)
	_ = waitCallSignalFor(t, a2WS, callEventInvite, cancelledCall.ID)
	_ = waitCallSignalFor(t, b1WS, callEventInvite, cancelledCall.ID)
	_ = waitCallSignalFor(t, b2WS, callEventInvite, cancelledCall.ID)
	cancelled := callAction(t, e, a1, cancelledCall.ID, "cancel", nil, http.StatusOK)
	assertPeer(t, "cancel response (A1)", cancelled, bob.UserID)
	assertEventPeer(t, "cancel -> A2", waitCallSignalFor(t, a2WS, callEventCancel, cancelledCall.ID),
		bob.UserID, alice.UserID, alice.UserID)
	assertEventPeer(t, "cancel -> B1", waitCallSignalFor(t, b1WS, callEventCancel, cancelledCall.ID),
		alice.UserID, alice.UserID, alice.UserID)
	assertEventPeer(t, "cancel -> B2", waitCallSignalFor(t, b2WS, callEventCancel, cancelledCall.ID),
		alice.UserID, alice.UserID, alice.UserID)

	// --- call.end sent by the callee --------------------------------------
	calleeEnded := callCreate(t, e, a1, chat.ID, "audio", "peer-end-callee", http.StatusCreated)
	_ = waitCallSignalFor(t, a2WS, callEventInvite, calleeEnded.ID)
	_ = waitCallSignalFor(t, b1WS, callEventInvite, calleeEnded.ID)
	_ = waitCallSignalFor(t, b2WS, callEventInvite, calleeEnded.ID)
	accepted = callAction(t, e, b1, calleeEnded.ID, "accept", nil, http.StatusOK)
	assertPeer(t, "accept response (B1)", accepted, alice.UserID)
	_ = waitCallSignalFor(t, a1WS, callEventAccept, calleeEnded.ID)
	_ = waitCallSignalFor(t, a2WS, callEventAccept, calleeEnded.ID)
	_ = waitCallSignalFor(t, b2WS, callEventAccept, calleeEnded.ID)
	ended = callAction(t, e, b2, calleeEnded.ID, "end", nil, http.StatusOK)
	assertPeer(t, "end response (B2)", ended, alice.UserID)
	assertEventPeer(t, "callee end -> A1", waitCallSignalFor(t, a1WS, callEventEnd, calleeEnded.ID),
		bob.UserID, alice.UserID, bob.UserID)
	assertEventPeer(t, "callee end -> A2", waitCallSignalFor(t, a2WS, callEventEnd, calleeEnded.ID),
		bob.UserID, alice.UserID, bob.UserID)
	assertEventPeer(t, "callee end -> B1", waitCallSignalFor(t, b1WS, callEventEnd, calleeEnded.ID),
		alice.UserID, alice.UserID, bob.UserID)

	// --- server-generated timeout -----------------------------------------
	// The timeout is the one call.end nobody sends over HTTP; its payload must
	// still be recipient-relative and carry an empty actor.
	e.srv.callRingTimeout = 100 * time.Millisecond
	timedOut := callCreate(t, e, a1, chat.ID, "audio", "peer-timeout", http.StatusCreated)
	_ = waitCallSignalFor(t, a2WS, callEventInvite, timedOut.ID)
	_ = waitCallSignalFor(t, b1WS, callEventInvite, timedOut.ID)
	_ = waitCallSignalFor(t, b2WS, callEventInvite, timedOut.ID)
	time.Sleep(150 * time.Millisecond)
	if err := e.srv.expireStaleCalls(context.Background()); err != nil {
		t.Fatalf("sweep: %v", err)
	}
	assertEventPeer(t, "timeout -> A2", waitCallSignalFor(t, a2WS, callEventEnd, timedOut.ID),
		bob.UserID, alice.UserID, "")
	assertEventPeer(t, "timeout -> B1", waitCallSignalFor(t, b1WS, callEventEnd, timedOut.ID),
		alice.UserID, alice.UserID, "")
	assertEventPeer(t, "timeout -> B2", waitCallSignalFor(t, b2WS, callEventEnd, timedOut.ID),
		alice.UserID, alice.UserID, "")
	assertPeer(t, "GET timed-out call (A1)", getCall(t, e, a1, timedOut.ID, http.StatusOK), bob.UserID)
	assertPeer(t, "GET timed-out call (B1)", getCall(t, e, b1, timedOut.ID, http.StatusOK), alice.UserID)
}

// TestCallPushCarriesOnlyOpaqueIDs pins the push contract for calls: the queue
// row names the recipient account/device and carries opaque ids only — no
// display name, username, peer JSON, LiveKit token or secret. The identities a
// client draws come from GET /v1/calls/{id}, which is viewer-relative.
func TestCallPushCarriesOnlyOpaqueIDs(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)
	setLiveKitTestEnv(t)

	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	e.srv.SetPush(push.NewService(push.NewStore(e.pool), log))
	e.do(http.MethodPut, "/v1/devices/"+b1.ID+"/push-token", b1.Token, b1.ID,
		map[string]any{"provider": "fcm", "token": "fcm-test-token-bob-0001"}, http.StatusOK, nil)

	created := callCreate(t, e, a1, chat.ID, "audio", "push-call-1", http.StatusCreated)

	// notifyCallPush is deliberately asynchronous; wait for the queue row.
	var queued int
	deadline := time.Now().Add(3 * time.Second)
	for {
		if err := e.pool.QueryRow(context.Background(),
			`SELECT count(*) FROM push_notifications WHERE user_id = $1`, bob.UserID).Scan(&queued); err != nil {
			t.Fatalf("push query: %v", err)
		}
		if queued > 0 || time.Now().After(deadline) {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if queued != 1 {
		t.Fatalf("call pushes queued for Bob = %d, want 1", queued)
	}

	var kind, chatID, callID, raw string
	if err := e.pool.QueryRow(context.Background(), `
		SELECT kind, coalesce(chat_id, ''), coalesce(call_id, ''), payload::text
		FROM push_notifications WHERE user_id = $1`, bob.UserID).Scan(&kind, &chatID, &callID, &raw); err != nil {
		t.Fatalf("push row: %v", err)
	}
	if kind != string(push.KindCall) || chatID != chat.ID || callID != created.ID {
		t.Fatalf("push row = kind %q chat %q call %q, want call/%s/%s", kind, chatID, callID, chat.ID, created.ID)
	}
	var payload map[string]string
	if err := json.Unmarshal([]byte(raw), &payload); err != nil {
		t.Fatalf("push payload is not a flat JSON object: %v (%s)", err, raw)
	}
	wantKeys := map[string]string{"kind": "call", "chat_id": chat.ID, "call_id": created.ID}
	if len(payload) != len(wantKeys) {
		t.Fatalf("push payload keys = %v, want exactly %v", payload, wantKeys)
	}
	for k, want := range wantKeys {
		if got := payload[k]; got != want {
			t.Fatalf("push payload[%s] = %q, want %q", k, got, want)
		}
	}
	lowerRaw := strings.ToLower(raw)
	for _, banned := range []string{
		"alice", "bob", "display", "username", "peer", "token", "secret",
		"livekit", "ciphertext", "avatar",
	} {
		if strings.Contains(lowerRaw, banned) {
			t.Fatalf("push payload contains %q: %s", banned, raw)
		}
	}
	if created.LiveKit != nil && strings.Contains(raw, created.LiveKit.Token) {
		t.Fatal("push payload contains the LiveKit token")
	}
	// Only the callee rings: the initiator has no push row of her own.
	if n := countScalar(t, e, `SELECT count(*) FROM push_notifications WHERE user_id = $1`, alice.UserID); n != 0 {
		t.Fatalf("pushes queued for the initiator = %d, want 0", n)
	}

	// GET is the only place identity comes from, and it is viewer-relative.
	assertPeer(t, "GET call (A1)", getCall(t, e, a1, created.ID, http.StatusOK), bob.UserID)
	bobView := getCall(t, e, b1, created.ID, http.StatusOK)
	assertPeer(t, "GET call (B1)", bobView, alice.UserID)
	if bobView.InitiatorID != alice.UserID {
		t.Fatalf("callee view initiator_id = %q, want %q", bobView.InitiatorID, alice.UserID)
	}
}
