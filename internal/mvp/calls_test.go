package mvp

// End-to-end tests for 1:1 calls: REST state machine, idempotency, the atomic
// busy guarantee, membership/block authorization, LiveKit token delivery,
// WebSocket signaling on the existing /v1/ws stream, and the ringing timeout.
//
// These tests use the real HTTP server, the real PostgreSQL schema and the real
// delivery dispatcher. Nothing is faked except the LiveKit SFU itself: the
// backend only mints a JWT, so the token is decoded and its HMAC verified
// instead of dialing a media server.

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// setLiveKitTestEnv configures LiveKit for one test and returns the config so
// the test can verify token signatures with the same secret.
func setLiveKitTestEnv(t *testing.T) liveKitConfig {
	t.Helper()
	cfg := liveKitConfig{
		key:    "lk_test_key",
		secret: strings.Repeat("k", 64),
		url:    "wss://livekit.test.example/livekit",
	}
	t.Setenv(liveKitENVKey, cfg.key)
	t.Setenv(liveKitENVSecret, cfg.secret)
	t.Setenv(liveKitENVURL, cfg.url)
	return cfg
}

func clearLiveKitTestEnv(t *testing.T) {
	t.Helper()
	t.Setenv(liveKitENVKey, "")
	t.Setenv(liveKitENVSecret, "")
	t.Setenv(liveKitENVURL, "")
}

func (e *env) createDirectChat(t *testing.T, caller device, peerID string) Chat {
	t.Helper()
	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", caller.Token, caller.ID,
		map[string]any{"peer_id": peerID}, http.StatusOK, &chat)
	return chat
}

func callCreate(t *testing.T, e *env, dev device, chatID, kind, clientCallID string, want int) createCallResponse {
	t.Helper()
	var out createCallResponse
	e.do(http.MethodPost, "/v1/chats/"+chatID+"/calls", dev.Token, dev.ID,
		map[string]any{"kind": kind, "client_call_id": clientCallID}, want, &out)
	return out
}

// callCreateErr performs a create that is expected to fail and returns the
// machine-readable error code.
func callCreateErr(t *testing.T, e *env, dev device, chatID, kind, clientCallID string, want int) string {
	t.Helper()
	var body ErrorBody
	e.do(http.MethodPost, "/v1/chats/"+chatID+"/calls", dev.Token, dev.ID,
		map[string]any{"kind": kind, "client_call_id": clientCallID}, want, &body)
	return body.Code
}

func callAction(t *testing.T, e *env, dev device, callID, action string, body any, want int) Call {
	t.Helper()
	var out Call
	e.do(http.MethodPost, "/v1/calls/"+callID+"/"+action, dev.Token, dev.ID, body, want, &out)
	return out
}

func callActionErr(t *testing.T, e *env, dev device, callID, action string, body any, want int) string {
	t.Helper()
	var errBody ErrorBody
	e.do(http.MethodPost, "/v1/calls/"+callID+"/"+action, dev.Token, dev.ID, body, want, &errBody)
	return errBody.Code
}

func getCall(t *testing.T, e *env, dev device, callID string, want int) Call {
	t.Helper()
	var out Call
	e.do(http.MethodGet, "/v1/calls/"+callID, dev.Token, dev.ID, nil, want, &out)
	return out
}

func countScalar(t *testing.T, e *env, sql string, args ...any) int {
	t.Helper()
	var n int
	if err := e.pool.QueryRow(context.Background(), sql, args...).Scan(&n); err != nil {
		t.Fatalf("count query: %v", err)
	}
	return n
}

func participantStateOf(t *testing.T, e *env, callID, userID string) string {
	t.Helper()
	var state string
	if err := e.pool.QueryRow(context.Background(), `
		SELECT state FROM call_participants WHERE call_id = $1 AND user_id = $2`,
		callID, userID).Scan(&state); err != nil {
		t.Fatalf("participant state: %v", err)
	}
	return state
}

// dialCallSocket opens the real delivery WebSocket for one device and drains
// the backlog until the ready frame, exactly like a client does.
func dialCallSocket(t *testing.T, e *env, dev device) *websocket.Conn {
	t.Helper()
	var ticket struct {
		Ticket string `json:"ticket"`
	}
	e.do(http.MethodPost, "/v1/ws-ticket", dev.Token, dev.ID, nil, http.StatusOK, &ticket)
	wsURL := "ws" + strings.TrimPrefix(e.http.URL, "http") +
		"/v1/ws?ticket=" + url.QueryEscape(ticket.Ticket) + "&since_seq=0"
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("dial delivery ws: %v", err)
	}
	t.Cleanup(func() { _ = conn.CloseNow() })
	for {
		readCtx, readCancel := context.WithTimeout(context.Background(), 5*time.Second)
		_, data, err := conn.Read(readCtx)
		readCancel()
		if err != nil {
			t.Fatalf("read delivery ready frame: %v", err)
		}
		var frame struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(data, &frame) == nil && frame.Type == "ready" {
			return conn
		}
	}
}

// waitCallSignal blocks until a call.* event of the wanted type arrives and
// returns its payload. Unrelated events (message.new, earlier call events) are
// skipped, like a real client router would.
func waitCallSignal(t *testing.T, conn *websocket.Conn, want string) map[string]any {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			t.Fatalf("delivery socket failed while waiting for %q: %v", want, err)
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
		return payload
	}
}

func TestCallSignalingLifecycle(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	carol := e.register("carol")

	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	c1 := e.login(carol, delivery.NewULID(), "Carol iPhone")

	chat := e.createDirectChat(t, a1, bob.UserID)
	cfg := setLiveKitTestEnv(t)

	// Bob's device listens before the call is created, like a real app.
	bobWS := dialCallSocket(t, e, b1)

	created := callCreate(t, e, a1, chat.ID, "audio", "client-call-1", http.StatusCreated)
	if created.ID == "" || created.Status != callStatusRinging || created.Kind != callKindAudio {
		t.Fatalf("created call = %+v", created.Call)
	}
	if created.Duplicate {
		t.Fatal("first create was reported as a duplicate")
	}
	if created.Peer == nil || created.Peer.ID != bob.UserID {
		t.Fatalf("peer = %+v, want Bob", created.Peer)
	}
	if created.RingExpiresAt == "" {
		t.Fatal("ringing call has no ring_expires_at")
	}
	if created.LiveKit == nil {
		t.Fatal("create response has no LiveKit credentials")
	}
	if created.LiveKit.Room != created.ID || created.LiveKit.Identity != a1.ID ||
		created.LiveKit.URL != cfg.url {
		t.Fatalf("livekit session = %+v", created.LiveKit)
	}
	// The caller's token must be a real, verifiable LiveKit token for this room
	// and this device.
	header, claims := decodeTestJWT(t, created.LiveKit.Token, cfg.secret)
	if header["alg"] != "HS256" {
		t.Fatalf("token alg = %v", header["alg"])
	}
	if claims["iss"] != cfg.key || claims["sub"] != a1.ID {
		t.Fatalf("token iss/sub = %v/%v, want %q/%q", claims["iss"], claims["sub"], cfg.key, a1.ID)
	}
	if video, _ := claims["video"].(map[string]any); video["room"] != created.ID {
		t.Fatalf("token room = %v, want %q", video["room"], created.ID)
	}

	// The callee's device receives exactly one invite, with the call metadata.
	invite := waitCallSignal(t, bobWS, callEventInvite)
	if invite["call_id"] != created.ID || invite["chat_id"] != chat.ID {
		t.Fatalf("invite payload = %v", invite)
	}
	if invite["status"] != callStatusRinging || invite["state"] != callStatusRinging {
		t.Fatalf("invite status/state = %v/%v", invite["status"], invite["state"])
	}
	if invite["kind"] != callKindAudio || invite["initiator_id"] != alice.UserID ||
		invite["actor_id"] != alice.UserID {
		t.Fatalf("invite metadata = %v", invite)
	}
	if _, hasToken := invite["livekit"]; hasToken {
		t.Fatal("call event leaked LiveKit credentials into the durable outbox")
	}

	// Idempotency: the same client_call_id returns the same call, 200 + duplicate,
	// with fresh credentials, and without a second invite.
	replay := callCreate(t, e, a1, chat.ID, "audio", "client-call-1", http.StatusOK)
	if replay.ID != created.ID || !replay.Duplicate {
		t.Fatalf("replay = %+v", replay)
	}
	if replay.LiveKit == nil || replay.LiveKit.Identity != a1.ID {
		t.Fatal("replay did not include caller credentials")
	}
	if n := countScalar(t, e, `SELECT count(*) FROM calls`); n != 1 {
		t.Fatalf("calls after replay = %d, want 1", n)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE device_id = $1 AND type = 'call.invite'`, b1.ID); n != 1 {
		t.Fatalf("call.invite events for Bob = %d, want 1 (duplicate invite)", n)
	}

	// Busy: the caller already has a live call.
	if code := callCreateErr(t, e, a1, chat.ID, "video", "client-call-2", http.StatusConflict); code != "busy" {
		t.Fatalf("caller busy code = %q", code)
	}
	// Busy: the callee is already ringing. Carol's attempt is recorded as a
	// terminal 'busy' history row for Carol, and never reaches Bob.
	chatCB := e.createDirectChat(t, c1, bob.UserID)
	if code := callCreateErr(t, e, c1, chatCB.ID, "audio", "carol-call-1", http.StatusConflict); code != "busy" {
		t.Fatalf("callee busy code = %q", code)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM calls WHERE status = 'busy'`); n != 1 {
		t.Fatalf("busy history rows = %d, want 1", n)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM call_participants WHERE user_id = $1`, bob.UserID); n != 1 {
		t.Fatalf("Bob participates in %d calls, want 1 (the real one)", n)
	}

	// Alice's second device learns about the outgoing call on its own stream.
	aliceWS := dialCallSocket(t, e, a1)

	// Accepting is the callee's job. The initiator cannot.
	if code := callActionErr(t, e, a1, created.ID, "accept", nil, http.StatusForbidden); code != "forbidden" {
		t.Fatalf("initiator accept code = %q", code)
	}
	accepted := callAction(t, e, b1, created.ID, "accept", nil, http.StatusOK)
	if accepted.Status != callStatusActive || accepted.AnsweredAt == "" {
		t.Fatalf("accepted = %+v", accepted)
	}
	if accepted.LiveKit == nil || accepted.LiveKit.Identity != b1.ID {
		t.Fatalf("accept livekit = %+v", accepted.LiveKit)
	}
	_, acceptClaims := decodeTestJWT(t, accepted.LiveKit.Token, cfg.secret)
	if acceptClaims["sub"] != b1.ID {
		t.Fatalf("accepter token sub = %v, want %q", acceptClaims["sub"], b1.ID)
	}
	if state := participantStateOf(t, e, created.ID, bob.UserID); state != "joined" {
		t.Fatalf("bob participant state = %q", state)
	}

	acceptEvent := waitCallSignal(t, aliceWS, callEventAccept)
	if acceptEvent["call_id"] != created.ID || acceptEvent["status"] != callStatusActive ||
		acceptEvent["actor_id"] != bob.UserID {
		t.Fatalf("call.accept payload = %v", acceptEvent)
	}

	// A retried accept is idempotent, not an error.
	if again := callAction(t, e, b1, created.ID, "accept", nil, http.StatusOK); again.Status != callStatusActive {
		t.Fatalf("repeated accept status = %q", again.Status)
	}
	// Wrong-state transitions are refused with a stable code.
	if code := callActionErr(t, e, b1, created.ID, "reject", nil, http.StatusConflict); code != "call_not_ringing" {
		t.Fatalf("reject on active code = %q", code)
	}
	if code := callActionErr(t, e, a1, created.ID, "cancel", nil, http.StatusConflict); code != "call_active" {
		t.Fatalf("cancel on active code = %q", code)
	}

	ended := callAction(t, e, a1, created.ID, "end", nil, http.StatusOK)
	if ended.Status != callStatusEnded || ended.EndReason != callEndReasonHangup || ended.EndedAt == "" {
		t.Fatalf("ended = %+v", ended)
	}
	endEvent := waitCallSignal(t, bobWS, callEventEnd)
	if endEvent["call_id"] != created.ID || endEvent["status"] != callStatusEnded ||
		endEvent["end_reason"] != callEndReasonHangup || endEvent["actor_id"] != alice.UserID {
		t.Fatalf("call.end payload = %v", endEvent)
	}
	// Duplicated hang-up is a no-op.
	if again := callAction(t, e, b1, created.ID, "end", nil, http.StatusOK); again.Status != callStatusEnded {
		t.Fatalf("repeated end status = %q", again.Status)
	}
	if code := callActionErr(t, e, b1, created.ID, "accept", nil, http.StatusConflict); code != "call_not_ringing" {
		t.Fatalf("accept after end code = %q", code)
	}
	if state := participantStateOf(t, e, created.ID, alice.UserID); state != "left" {
		t.Fatalf("alice participant state = %q", state)
	}
	// Ending a call frees both accounts for the next one.
	if fresh := callCreate(t, e, a1, chat.ID, "video", "client-call-3", http.StatusCreated); fresh.Kind != callKindVideo {
		t.Fatalf("new call after end = %+v", fresh.Call)
	}
}

func TestCallRejectCancelHistoryAndAuthorization(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	carol := e.register("carol")

	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	c1 := e.login(carol, delivery.NewULID(), "Carol iPhone")

	chat := e.createDirectChat(t, a1, bob.UserID)
	chatAC := e.createDirectChat(t, a1, carol.UserID)
	setLiveKitTestEnv(t)

	// --- rejected call -----------------------------------------------------
	rejectedCall := callCreate(t, e, a1, chat.ID, "audio", "reject-1", http.StatusCreated)
	if code := callActionErr(t, e, a1, rejectedCall.ID, "reject", nil, http.StatusForbidden); code != "forbidden" {
		t.Fatalf("initiator reject code = %q", code)
	}
	if code := callActionErr(t, e, b1, rejectedCall.ID, "reject", map[string]any{"reason": "nope"}, http.StatusBadRequest); code != "invalid_reason" {
		t.Fatalf("invalid reject reason code = %q", code)
	}
	rejected := callAction(t, e, b1, rejectedCall.ID, "reject", map[string]any{"reason": "declined"}, http.StatusOK)
	if rejected.Status != callStatusDeclined || rejected.EndReason != callEndReasonDeclined || rejected.EndedAt == "" {
		t.Fatalf("rejected = %+v", rejected)
	}
	// Replaying the reject is idempotent.
	if again := callAction(t, e, b1, rejectedCall.ID, "reject", nil, http.StatusOK); again.Status != callStatusDeclined {
		t.Fatalf("repeated reject status = %q", again.Status)
	}
	if code := callActionErr(t, e, b1, rejectedCall.ID, "accept", nil, http.StatusConflict); code != "call_not_ringing" {
		t.Fatalf("accept after reject code = %q", code)
	}
	if code := callActionErr(t, e, a1, rejectedCall.ID, "cancel", nil, http.StatusConflict); code != "call_not_ringing" {
		t.Fatalf("cancel after reject code = %q", code)
	}
	if state := participantStateOf(t, e, rejectedCall.ID, bob.UserID); state != "declined" {
		t.Fatalf("bob participant state = %q", state)
	}
	// A declined call is over; the generic end endpoint reports it idempotently.
	if ended := callAction(t, e, a1, rejectedCall.ID, "end", nil, http.StatusOK); ended.Status != callStatusDeclined {
		t.Fatalf("end on declined call = %q", ended.Status)
	}

	// --- cancelled call ----------------------------------------------------
	cancelledCall := callCreate(t, e, a1, chat.ID, "video", "cancel-1", http.StatusCreated)
	if code := callActionErr(t, e, b1, cancelledCall.ID, "cancel", nil, http.StatusForbidden); code != "forbidden" {
		t.Fatalf("callee cancel code = %q", code)
	}
	cancelled := callAction(t, e, a1, cancelledCall.ID, "cancel", nil, http.StatusOK)
	if cancelled.Status != callStatusEnded || cancelled.EndReason != callEndReasonCanceled {
		t.Fatalf("cancelled = %+v", cancelled)
	}
	if again := callAction(t, e, a1, cancelledCall.ID, "cancel", nil, http.StatusOK); again.Status != callStatusEnded {
		t.Fatalf("repeated cancel status = %q", again.Status)
	}
	if code := callActionErr(t, e, b1, cancelledCall.ID, "accept", nil, http.StatusConflict); code != "call_not_ringing" {
		t.Fatalf("accept after cancel code = %q", code)
	}

	// --- reads -------------------------------------------------------------
	live := callCreate(t, e, a1, chat.ID, "audio", "history-live", http.StatusCreated)
	if got := getCall(t, e, a1, live.ID, http.StatusOK); got.ID != live.ID {
		t.Fatalf("get call = %+v", got)
	}
	if got := getCall(t, e, b1, live.ID, http.StatusOK); got.Peer == nil || got.Peer.ID != alice.UserID {
		t.Fatalf("callee view peer = %+v, want Alice", got.Peer)
	}
	// A non-participant must not learn that the call exists.
	var notFound ErrorBody
	e.do(http.MethodGet, "/v1/calls/"+live.ID, c1.Token, c1.ID, nil, http.StatusNotFound, &notFound)
	if notFound.Code != "not_found" {
		t.Fatalf("non-participant get code = %q", notFound.Code)
	}
	e.do(http.MethodGet, "/v1/calls/01JZZZZZZZZZZZZZZZZZZZZZZZ", c1.Token, c1.ID, nil, http.StatusNotFound, &notFound)
	if notFound.Code != "not_found" {
		t.Fatalf("unknown call get code = %q", notFound.Code)
	}
	// Cancel the live one so history is terminal-only below.
	callAction(t, e, a1, live.ID, "cancel", nil, http.StatusOK)

	var history struct {
		Calls   []Call `json:"calls"`
		HasMore bool   `json:"has_more"`
	}
	e.do(http.MethodGet, "/v1/calls/history", a1.Token, a1.ID, nil, http.StatusOK, &history)
	if len(history.Calls) != 3 {
		t.Fatalf("history calls = %d, want 3: %+v", len(history.Calls), history.Calls)
	}
	statuses := map[string]int{}
	for _, call := range history.Calls {
		statuses[call.Status]++
		if call.Peer == nil {
			t.Fatalf("history call %s has no peer", call.ID)
		}
	}
	if statuses[callStatusDeclined] != 1 || statuses[callStatusEnded] != 2 {
		t.Fatalf("history statuses = %v", statuses)
	}
	e.do(http.MethodGet, "/v1/calls/history?limit=2", a1.Token, a1.ID, nil, http.StatusOK, &history)
	if len(history.Calls) != 2 || !history.HasMore {
		t.Fatalf("history page = %d calls, has_more=%v", len(history.Calls), history.HasMore)
	}
	// Cursors: a call id pages backwards through ULID order, and an RFC 3339
	// timestamp cursor is accepted for clients that page by time instead.
	var fullHistory struct {
		Calls []Call `json:"calls"`
	}
	e.do(http.MethodGet, "/v1/calls/history", a1.Token, a1.ID, nil, http.StatusOK, &fullHistory)
	if len(fullHistory.Calls) != 3 {
		t.Fatalf("full history = %d calls, want 3", len(fullHistory.Calls))
	}
	oldest := fullHistory.Calls[len(fullHistory.Calls)-1].ID
	e.do(http.MethodGet, "/v1/calls/history?before="+oldest, a1.Token, a1.ID, nil, http.StatusOK, &history)
	if len(history.Calls) != 0 {
		t.Fatalf("id cursor returned %d calls, want 0", len(history.Calls))
	}
	future := url.QueryEscape(time.Now().UTC().Add(time.Hour).Format(time.RFC3339))
	e.do(http.MethodGet, "/v1/calls/history?before="+future, a1.Token, a1.ID, nil, http.StatusOK, &history)
	if len(history.Calls) != 3 {
		t.Fatalf("time cursor returned %d calls, want 3", len(history.Calls))
	}
	// Bob sees the calls he participated in, from the callee's perspective.
	e.do(http.MethodGet, "/v1/calls/history", c1.Token, c1.ID, nil, http.StatusOK, &history)
	if len(history.Calls) != 0 {
		t.Fatalf("Carol sees %d calls, want 0", len(history.Calls))
	}

	// --- authorization -----------------------------------------------------
	// Not a member of the chat.
	if code := callCreateErr(t, e, c1, chat.ID, "audio", "not-member", http.StatusForbidden); code != "forbidden" {
		t.Fatalf("not-member code = %q", code)
	}
	// Group chats are intentionally out of scope for alpha.
	var group Chat
	e.do(http.MethodPost, "/v1/chats/group", a1.Token, a1.ID,
		map[string]any{"title": "Calls", "member_ids": []string{bob.UserID, carol.UserID}},
		http.StatusCreated, &group)
	if code := callCreateErr(t, e, a1, group.ID, "audio", "group-call", http.StatusConflict); code != "calls_not_supported" {
		t.Fatalf("group call code = %q", code)
	}
	// The official NEXUS chat cannot be called.
	var system struct {
		ChatID string `json:"chat_id"`
	}
	e.do(http.MethodGet, "/v1/system/chat", a1.Token, a1.ID, nil, http.StatusOK, &system)
	if code := callCreateErr(t, e, a1, system.ChatID, "audio", "system-call", http.StatusForbidden); code != "system_chat" {
		t.Fatalf("system chat code = %q", code)
	}
	// Blocked users cannot call each other.
	e.do(http.MethodPost, "/v1/blocks/"+alice.UserID, c1.Token, c1.ID, nil, http.StatusOK, nil)
	if code := callCreateErr(t, e, a1, chatAC.ID, "audio", "blocked-call", http.StatusForbidden); code != "blocked" {
		t.Fatalf("blocked code = %q", code)
	}

	// --- validation --------------------------------------------------------
	var errBody ErrorBody
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/calls", a1.Token, a1.ID,
		map[string]any{"kind": "text", "client_call_id": "bad-kind"}, http.StatusBadRequest, &errBody)
	if errBody.Code != "invalid_kind" {
		t.Fatalf("invalid kind code = %q", errBody.Code)
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/calls", a1.Token, a1.ID,
		map[string]any{"kind": "audio"}, http.StatusBadRequest, &errBody)
	if errBody.Code != "invalid_client_call_id" {
		t.Fatalf("missing client_call_id code = %q", errBody.Code)
	}
	e.do(http.MethodGet, "/v1/calls/history?limit=0", a1.Token, a1.ID, nil, http.StatusBadRequest, &errBody)
	if errBody.Code != "invalid_limit" {
		t.Fatalf("invalid limit code = %q", errBody.Code)
	}
	e.do(http.MethodGet, "/v1/calls/history?before=nope", a1.Token, a1.ID, nil, http.StatusBadRequest, &errBody)
	if errBody.Code != "invalid_before" {
		t.Fatalf("invalid before code = %q", errBody.Code)
	}
	// Every call route is authenticated.
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/calls", "", "", map[string]any{}, http.StatusUnauthorized, nil)
	e.do(http.MethodGet, "/v1/calls/history", "", "", nil, http.StatusUnauthorized, nil)
	e.do(http.MethodPost, "/v1/calls/"+live.ID+"/end", "", "", nil, http.StatusUnauthorized, nil)
}

func TestCallRingingTimeout(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)
	setLiveKitTestEnv(t)

	// Compress 30 seconds into 100 milliseconds; the state machine is the same.
	e.srv.callRingTimeout = 100 * time.Millisecond

	bobWS := dialCallSocket(t, e, b1)
	created := callCreate(t, e, a1, chat.ID, "audio", "timeout-1", http.StatusCreated)
	_ = waitCallSignal(t, bobWS, callEventInvite)

	// Nothing happens for longer than the timeout; the sweeper must end it.
	time.Sleep(150 * time.Millisecond)
	if err := e.srv.expireStaleCalls(context.Background()); err != nil {
		t.Fatalf("sweep: %v", err)
	}

	call := getCall(t, e, a1, created.ID, http.StatusOK)
	if call.Status != callStatusMissed || call.EndReason != callEndReasonTimeout || call.EndedAt == "" {
		t.Fatalf("timed-out call = %+v", call)
	}
	// The timeout is server-generated: the event must reach both accounts even
	// though neither sent anything after the invite.
	endEvent := waitCallSignal(t, bobWS, callEventEnd)
	if endEvent["call_id"] != created.ID || endEvent["status"] != callStatusMissed ||
		endEvent["end_reason"] != callEndReasonTimeout {
		t.Fatalf("timeout event = %v", endEvent)
	}
	if actor, ok := endEvent["actor_id"]; ok && actor != "" {
		t.Fatalf("timeout actor = %v, want empty (server)", actor)
	}
	// Participant bookkeeping: the caller left, the callee never answered.
	if state := participantStateOf(t, e, created.ID, alice.UserID); state != "left" {
		t.Fatalf("caller state after timeout = %q", state)
	}
	if state := participantStateOf(t, e, created.ID, bob.UserID); state != "missed" {
		t.Fatalf("callee state after timeout = %q", state)
	}
	if code := callActionErr(t, e, b1, created.ID, "accept", nil, http.StatusConflict); code != "call_not_ringing" {
		t.Fatalf("accept after timeout code = %q", code)
	}
	// The timeout releases the busy guard: a new call is possible.
	if fresh := callCreate(t, e, a1, chat.ID, "audio", "timeout-2", http.StatusCreated); fresh.ID == "" {
		t.Fatal("could not start a call after a timeout")
	}
	// The sweeper is idempotent: a second pass does not rewrite terminal rows.
	if err := e.srv.expireStaleCalls(context.Background()); err != nil {
		t.Fatalf("second sweep: %v", err)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM calls WHERE id = $1 AND status = 'missed'`, created.ID); n != 1 {
		t.Fatalf("missed rows = %d, want 1", n)
	}
}

func TestCallRequiresLiveKitConfiguration(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)
	// No LiveKit env: the API must refuse to create a call rather than issue an
	// unusable token.
	clearLiveKitTestEnv(t)

	var errBody ErrorBody
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/calls", a1.Token, a1.ID,
		map[string]any{"kind": "audio", "client_call_id": "no-livekit"}, http.StatusServiceUnavailable, &errBody)
	if errBody.Code != "livekit_unavailable" {
		t.Fatalf("code = %q, want livekit_unavailable", errBody.Code)
	}
	if errBody.Detail != "" && strings.Contains(strings.ToLower(errBody.Detail), "token") {
		t.Fatalf("unavailable detail mentions a token: %q", errBody.Detail)
	}
	// The rejected request must not leave a call or an invite behind.
	if n := countScalar(t, e, `SELECT count(*) FROM calls`); n != 0 {
		t.Fatalf("calls after refusal = %d, want 0", n)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE type LIKE 'call.%'`); n != 0 {
		t.Fatalf("call events after refusal = %d, want 0", n)
	}
}

// createCallHTTP posts a create request without asserting the outcome, so two
// goroutines can race without one of them being the test goroutine.
func createCallHTTP(t *testing.T, e *env, dev device, chatID, clientCallID string) (int, []byte) {
	t.Helper()
	raw, err := json.Marshal(map[string]any{"kind": "audio", "client_call_id": clientCallID})
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	req, err := http.NewRequest(http.MethodPost, e.http.URL+"/v1/chats/"+chatID+"/calls", bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("request: %v", err)
	}
	req.Header.Set("Authorization", "Bearer "+dev.Token)
	req.Header.Set("X-Device-Id", dev.ID)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, []byte(err.Error())
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, data
}

// TestCallConcurrentBusyIsAtomic races two callers towards the same callee. The
// database partial unique index must let exactly one live call exist: no
// double-ring, no orphaned participant, no second invite.
func TestCallConcurrentBusyIsAtomic(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	carol := e.register("carol")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	c1 := e.login(carol, delivery.NewULID(), "Carol iPhone")
	chatAB := e.createDirectChat(t, a1, bob.UserID)
	chatCB := e.createDirectChat(t, c1, bob.UserID)
	setLiveKitTestEnv(t)

	type outcome struct {
		status int
		body   []byte
	}
	start := make(chan struct{})
	results := make(chan outcome, 2)
	go func() {
		<-start
		status, body := createCallHTTP(t, e, a1, chatAB.ID, "race-alice")
		results <- outcome{status, body}
	}()
	go func() {
		<-start
		status, body := createCallHTTP(t, e, c1, chatCB.ID, "race-carol")
		results <- outcome{status, body}
	}()
	close(start)

	created, busy := 0, 0
	for i := 0; i < 2; i++ {
		res := <-results
		switch res.status {
		case http.StatusCreated:
			created++
		case http.StatusConflict:
			var body ErrorBody
			if err := json.Unmarshal(res.body, &body); err != nil || body.Code != "busy" {
				t.Fatalf("conflict body = %s", res.body)
			}
			busy++
		default:
			t.Fatalf("unexpected status %d: %s", res.status, res.body)
		}
	}
	if created != 1 || busy != 1 {
		t.Fatalf("race outcome: %d created, %d busy; want 1 and 1", created, busy)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM calls WHERE status IN ('ringing', 'active')`); n != 1 {
		t.Fatalf("live calls after race = %d, want 1", n)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM call_participants WHERE user_id = $1 AND state IN ('invited', 'joined')`, bob.UserID); n != 1 {
		t.Fatalf("Bob live participations = %d, want 1", n)
	}
	if n := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE device_id = $1 AND type = 'call.invite'`, b1.ID); n != 1 {
		t.Fatalf("Bob invites after race = %d, want 1", n)
	}
}
