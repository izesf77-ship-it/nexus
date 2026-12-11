package mvp

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// --- unit: privacy filtering ----------------------------------------------

func TestDecidePresencePrivacy(t *testing.T) {
	now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	recent := now.Add(-30 * time.Minute)
	today := now.Add(-3 * time.Hour)
	thisWeek := now.Add(-50 * time.Hour)
	longAgo := now.Add(-30 * 24 * time.Hour)

	cases := []struct {
		name       string
		in         presenceVisibilityInput
		wantStatus string
		wantExact  bool
		wantCoarse string
	}{
		{
			name:       "all shows online and exact last seen",
			in:         presenceVisibilityInput{Privacy: "all", Online: true, LastSeen: &recent, Now: now},
			wantStatus: "online", wantExact: true,
		},
		{
			name:       "all shows offline and exact last seen",
			in:         presenceVisibilityInput{Privacy: "all", Online: false, LastSeen: &today, Now: now},
			wantStatus: "offline", wantExact: true,
		},
		{
			name:       "nobody keeps online but hides the exact moment",
			in:         presenceVisibilityInput{Privacy: "nobody", Online: true, LastSeen: &recent, Now: now},
			wantStatus: "online", wantCoarse: presenceCoarseRecently,
		},
		{
			name:       "nobody offline returns a coarse bucket only",
			in:         presenceVisibilityInput{Privacy: "nobody", Online: false, LastSeen: &today, Now: now},
			wantStatus: "offline", wantCoarse: presenceCoarseToday,
		},
		{
			name:       "contacts sees a contact in full",
			in:         presenceVisibilityInput{Privacy: "contacts", IsContact: true, Online: true, LastSeen: &recent, Now: now},
			wantStatus: "online", wantExact: true,
		},
		{
			name:       "contacts hides a stranger behind offline",
			in:         presenceVisibilityInput{Privacy: "contacts", IsContact: false, Online: true, LastSeen: &recent, Now: now},
			wantStatus: "offline", wantCoarse: presenceCoarseRecently,
		},
		{
			name:       "never exception forces offline even while online",
			in:         presenceVisibilityInput{Privacy: "all", Exception: "never", Online: true, LastSeen: &recent, Now: now},
			wantStatus: "offline", wantCoarse: presenceCoarseRecently,
		},
		{
			name:       "always exception wins over nobody",
			in:         presenceVisibilityInput{Privacy: "nobody", Exception: "always", Online: true, LastSeen: &today, Now: now},
			wantStatus: "online", wantExact: true,
		},
		{
			name:       "blocking hides everything",
			in:         presenceVisibilityInput{Privacy: "all", Blocked: true, Online: true, LastSeen: &recent, Now: now},
			wantStatus: "offline",
		},
		{
			name:       "self always sees the exact truth",
			in:         presenceVisibilityInput{Privacy: "nobody", IsSelf: true, Online: true, LastSeen: &recent, Now: now},
			wantStatus: "online", wantExact: true,
		},
		{
			name:       "unknown privacy fails closed",
			in:         presenceVisibilityInput{Privacy: "friends", Online: true, LastSeen: &recent, Now: now},
			wantStatus: "offline", wantCoarse: presenceCoarseRecently,
		},
		{
			name:       "week bucket",
			in:         presenceVisibilityInput{Privacy: "nobody", LastSeen: &thisWeek, Now: now},
			wantStatus: "offline", wantCoarse: presenceCoarseWeek,
		},
		{
			name:       "long ago bucket",
			in:         presenceVisibilityInput{Privacy: "nobody", LastSeen: &longAgo, Now: now},
			wantStatus: "offline", wantCoarse: presenceCoarseLongAgo,
		},
		{
			name:       "future last seen is clamped to recently",
			in:         presenceVisibilityInput{Privacy: "nobody", LastSeen: ptrTime(now.Add(5 * time.Minute)), Now: now},
			wantStatus: "offline", wantCoarse: presenceCoarseRecently,
		},
		{
			name:       "never seen has no bucket",
			in:         presenceVisibilityInput{Privacy: "all", Online: false, Now: now},
			wantStatus: "offline",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			view := decidePresence(tc.in)
			if view.Status != tc.wantStatus {
				t.Fatalf("status = %q, want %q", view.Status, tc.wantStatus)
			}
			if (view.LastSeenAt != nil) != tc.wantExact {
				t.Fatalf("last_seen exact = %v, want %v", view.LastSeenAt, tc.wantExact)
			}
			if view.LastSeenAt != nil && !view.LastSeenAt.Equal(*tc.in.LastSeen) {
				t.Fatalf("last_seen = %v, want %v", view.LastSeenAt, tc.in.LastSeen)
			}
			if view.LastSeenCoarse != tc.wantCoarse {
				t.Fatalf("coarse = %q, want %q", view.LastSeenCoarse, tc.wantCoarse)
			}
		})
	}
}

func TestNormalizePresenceExceptions(t *testing.T) {
	self := "01ARZ3NDEKTSV4RRFFQ69G5FAV"
	other := "01ARZ3NDEKTSV4RRFFQ69G5FAW"
	if _, err := normalizePresenceExceptions([]string{other, " "}, self); err == nil {
		t.Fatal("blank id was accepted")
	}
	got, err := normalizePresenceExceptions([]string{other, other}, self)
	if err != nil {
		t.Fatalf("valid list rejected: %v", err)
	}
	if len(got) != 1 || got[0] != other {
		t.Fatalf("dedupe = %+v", got)
	}
	if _, err := normalizePresenceExceptions([]string{self}, self); err == nil {
		t.Fatal("self exception was accepted")
	}
	if _, err := normalizePresenceExceptions([]string{"not-a-ulid"}, self); err == nil {
		t.Fatal("invalid id was accepted")
	}
}

// --- unit: in-memory hub, typing lifetime and non-persistence --------------

func TestPresenceHubTracksDevicesAndExpiresTyping(t *testing.T) {
	clock := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	hub := NewPresenceHub()
	hub.now = func() time.Time { return clock }

	var mu sync.Mutex
	aliceFrames := 0
	var bobFrames [][]byte
	aliceConn, aliceOnline := hub.Add("alice", "device-a", func(frame []byte) error {
		mu.Lock()
		aliceFrames++
		mu.Unlock()
		return nil
	})
	if !aliceOnline {
		t.Fatal("first socket did not produce an online transition")
	}
	aliceDeliveryConn, online := hub.Add("alice", "device-a", nil)
	if online {
		t.Fatal("second socket for the same account reported online again")
	}
	bobConn, _ := hub.Add("bob", "device-b", func(frame []byte) error {
		bobFrames = append(bobFrames, append([]byte(nil), frame...))
		return nil
	})
	// Delivery-only sockets count as online but never receive ephemeral frames.
	carolConn, _ := hub.Add("carol", "device-c", nil)
	if !hub.IsOnline("carol") {
		t.Fatal("delivery-only socket is not online")
	}
	if n := hub.SendToUser("carol", []byte(`{"type":"typing"}`)); n != 0 {
		t.Fatalf("delivery-only socket received %d ephemeral frames", n)
	}
	if devices := hub.OnlineDevices("alice"); len(devices) != 1 || devices[0] != "device-a" {
		t.Fatalf("online devices = %+v", devices)
	}

	// Typing: first event broadcasts, identical kind only extends, kind switch
	// broadcasts again.
	expires, broadcast := hub.NoteTyping("alice", "chat-1", "text")
	if !broadcast || !expires.Equal(clock.Add(presenceTypingTTL)) {
		t.Fatalf("first typing = (%v, %v)", expires, broadcast)
	}
	clock = clock.Add(2 * time.Second)
	expires, broadcast = hub.NoteTyping("alice", "chat-1", "text")
	if broadcast {
		t.Fatal("duplicate typing was broadcast again")
	}
	if !expires.Equal(clock.Add(presenceTypingTTL)) {
		t.Fatalf("deduplicated typing did not extend expiry: %v", expires)
	}
	if _, broadcast = hub.NoteTyping("alice", "chat-1", "voice"); !broadcast {
		t.Fatal("switching typing kind was suppressed")
	}
	if got := hub.ActiveTypingCount(); got != 1 {
		t.Fatalf("active typing = %d", got)
	}
	// The frame is sent to live sockets only; the hub keeps no message copy.
	if n := hub.SendToUsers([]string{"bob"}, []byte(`{"type":"typing"}`)); n != 1 {
		t.Fatalf("typing fan-out delivered to %d sockets", n)
	}
	if len(bobFrames) != 1 {
		t.Fatalf("bob frames = %d", len(bobFrames))
	}

	// Auto-expiry: after the TTL the indicator is gone and nothing was stored.
	clock = clock.Add(presenceTypingTTL + time.Second)
	if _, _, ok := hub.TypingState("alice", "chat-1"); ok {
		t.Fatal("typing indicator did not expire")
	}
	if got := hub.ActiveTypingCount(); got != 0 {
		t.Fatalf("typing entries after expiry = %d", got)
	}

	// Disconnect: an account goes offline only when its last socket goes away.
	if hub.Remove(aliceConn) {
		t.Fatal("account went offline while a second socket was still live")
	}
	if !hub.Remove(aliceDeliveryConn) {
		t.Fatal("last socket of alice did not produce an offline transition")
	}
	if !hub.Remove(bobConn) || !hub.Remove(carolConn) {
		t.Fatal("last socket did not produce an offline transition")
	}
	if hub.IsOnline("alice") || hub.IsOnline("bob") {
		t.Fatal("account still online after disconnect")
	}
	// A fresh hub knows nothing: the whole layer is memory only.
	if NewPresenceHub().ActiveTypingCount() != 0 {
		t.Fatal("a new hub inherited typing state")
	}
}

// --- e2e helpers -----------------------------------------------------------

// wsClient owns the only reader goroutine of a test socket. coder/websocket
// closes the whole connection when a Read context expires, so waiting "no frame
// for N ms" by cancelling a Read would kill a socket the test still needs. The
// reader pumps every frame into a channel instead; waiting is done on the
// channel and never on the connection.
type wsClient struct {
	conn   *websocket.Conn
	frames chan map[string]any
	errs   chan error
}

func newWSClient(conn *websocket.Conn) *wsClient {
	c := &wsClient{
		conn:   conn,
		frames: make(chan map[string]any, 256),
		errs:   make(chan error, 1),
	}
	go func() {
		for {
			_, data, err := conn.Read(context.Background())
			if err != nil {
				c.errs <- err
				return
			}
			var frame map[string]any
			if err := json.Unmarshal(data, &frame); err != nil {
				continue
			}
			select {
			case c.frames <- frame:
			case <-time.After(2 * time.Second):
				// A test that stops draining its socket must not deadlock the
				// reader; dropping the frame is enough for diagnosis.
			}
		}
	}()
	return c
}

func (c *wsClient) waitFrame(t *testing.T, wantType string, timeout time.Duration) map[string]any {
	t.Helper()
	deadline := time.After(timeout)
	for {
		select {
		case frame := <-c.frames:
			if frame["type"] == wantType {
				return frame
			}
		case err := <-c.errs:
			t.Fatalf("socket closed while waiting for a %q frame: %v", wantType, err)
		case <-deadline:
			t.Fatalf("timed out waiting for a %q frame", wantType)
		}
	}
}

// expectNoFrame drains the socket for the whole window and fails if the
// unwanted frame type shows up. Silence is success.
func (c *wsClient) expectNoFrame(t *testing.T, unwanted string, window time.Duration) {
	t.Helper()
	deadline := time.After(window)
	for {
		select {
		case frame := <-c.frames:
			if frame["type"] == unwanted {
				t.Fatalf("received unwanted %q frame: %v", unwanted, frame)
			}
		case err := <-c.errs:
			t.Fatalf("socket closed while checking for %q: %v", unwanted, err)
		case <-deadline:
			return
		}
	}
}

func (c *wsClient) write(t *testing.T, payload any) {
	t.Helper()
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := c.conn.Write(ctx, websocket.MessageText, raw); err != nil {
		t.Fatalf("presence ws write: %v", err)
	}
}

func (c *wsClient) close() { _ = c.conn.CloseNow() }

func wsURLFor(e *env, pathAndQuery string) string {
	return "ws" + strings.TrimPrefix(e.http.URL, "http") + pathAndQuery
}

func presenceTicketFor(t *testing.T, e *env, dev device) string {
	t.Helper()
	var ticket struct {
		Ticket string `json:"ticket"`
	}
	e.do(http.MethodPost, "/v1/ws-ticket", dev.Token, dev.ID, nil, http.StatusOK, &ticket)
	if ticket.Ticket == "" {
		t.Fatal("empty ws ticket")
	}
	return ticket.Ticket
}

func dialPresenceWS(t *testing.T, e *env, dev device) *wsClient {
	t.Helper()
	ticket := presenceTicketFor(t, e, dev)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx,
		wsURLFor(e, "/v1/ws/presence?ticket="+url.QueryEscape(ticket)), nil)
	if err != nil {
		t.Fatalf("dial presence ws: %v", err)
	}
	readyCtx, readyCancel := context.WithTimeout(context.Background(), 5*time.Second)
	_, data, err := conn.Read(readyCtx)
	readyCancel()
	if err != nil {
		t.Fatalf("read presence ready: %v", err)
	}
	var ready map[string]any
	if err := json.Unmarshal(data, &ready); err != nil || ready["type"] != "ready" {
		t.Fatalf("first presence frame = %s, want ready", data)
	}
	return newWSClient(conn)
}

func dialDeliveryWS(t *testing.T, e *env, dev device) *wsClient {
	t.Helper()
	ticket := presenceTicketFor(t, e, dev)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx,
		wsURLFor(e, "/v1/ws?ticket="+url.QueryEscape(ticket)+"&since_seq=0"), nil)
	if err != nil {
		t.Fatalf("dial delivery ws: %v", err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			t.Fatal("delivery ws never became ready")
		}
		readyCtx, readyCancel := context.WithTimeout(context.Background(), remaining)
		_, data, err := conn.Read(readyCtx)
		readyCancel()
		if err != nil {
			t.Fatalf("read delivery frame: %v", err)
		}
		var frame map[string]any
		if err := json.Unmarshal(data, &frame); err != nil {
			t.Fatalf("delivery frame is not JSON: %v", err)
		}
		if frame["type"] == "ready" {
			return newWSClient(conn)
		}
	}
}

func getPresence(t *testing.T, e *env, viewer device, targetID string) presenceResponse {
	t.Helper()
	var pres presenceResponse
	e.do(http.MethodGet, "/v1/users/"+targetID+"/presence", viewer.Token, viewer.ID, nil, http.StatusOK, &pres)
	return pres
}

func waitPresenceStatus(t *testing.T, e *env, viewer device, targetID, want string, timeout time.Duration) presenceResponse {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		pres := getPresence(t, e, viewer, targetID)
		if pres.Status == want {
			return pres
		}
		if time.Now().After(deadline) {
			t.Fatalf("presence of %s stayed %q, want %q (last=%+v)", targetID, pres.Status, want, pres)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func ptrTime(t time.Time) *time.Time { return &t }

func newClientMsgID() string { return uuid.NewString() }

// --- e2e: presence follows the delivery socket -----------------------------

func TestPresenceFromDeliverySocket(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")

	// Never seen: offline and no last-seen information at all.
	pres := getPresence(t, e, b1, alice.UserID)
	if pres.Status != "offline" || pres.LastSeenAt != "" || pres.LastSeenCoarse != "" {
		t.Fatalf("never-seen presence = %+v", pres)
	}

	// Alice opens the ordinary delivery socket; that alone makes her online.
	client := dialDeliveryWS(t, e, a1)
	online := waitPresenceStatus(t, e, b1, alice.UserID, "online", 5*time.Second)
	if online.LastSeenAt == "" {
		t.Fatalf("online presence without exact last_seen_at: %+v", online)
	}
	if _, err := time.Parse(time.RFC3339, online.LastSeenAt); err != nil {
		t.Fatalf("last_seen_at is not RFC3339: %v", online.LastSeenAt)
	}

	// Closing the socket must publish offline and persist the moment.
	client.close()
	offline := waitPresenceStatus(t, e, b1, alice.UserID, "offline", 5*time.Second)
	if offline.LastSeenAt == "" {
		t.Fatalf("offline presence without exact last_seen_at: %+v", offline)
	}
}

// --- e2e: privacy settings and server-side filtering ----------------------

func TestPresencePrivacyAPI(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")

	// Bob is online during the whole test so hidden-vs-visible is meaningful.
	bobClient := dialDeliveryWS(t, e, b1)
	defer bobClient.close()
	waitPresenceStatus(t, e, a1, bob.UserID, "online", 5*time.Second)

	var privacy presencePrivacyBody
	e.do(http.MethodGet, "/v1/privacy/presence", b1.Token, b1.ID, nil, http.StatusOK, &privacy)
	if privacy.Privacy != "all" || privacy.Allow == nil || privacy.Never == nil {
		t.Fatalf("default privacy = %+v (arrays must be present)", privacy)
	}

	// Default 'all': Alice sees Bob online with the exact moment.
	pres := getPresence(t, e, a1, bob.UserID)
	if pres.Status != "online" || pres.LastSeenAt == "" {
		t.Fatalf("all-privacy presence = %+v", pres)
	}

	// 'nobody': online is still visible, the exact moment is replaced by a bucket.
	e.do(http.MethodPut, "/v1/privacy/presence", b1.Token, b1.ID,
		map[string]any{"privacy": "nobody", "allow": []string{}, "never": []string{}}, http.StatusOK, &privacy)
	if privacy.Privacy != "nobody" {
		t.Fatalf("nobody privacy = %+v", privacy)
	}
	pres = getPresence(t, e, a1, bob.UserID)
	if pres.Status != "online" || pres.LastSeenAt != "" || pres.LastSeenCoarse != presenceCoarseRecently {
		t.Fatalf("nobody presence = %+v", pres)
	}
	// Self is always exact.
	self := getPresence(t, e, b1, bob.UserID)
	if self.LastSeenAt == "" {
		t.Fatalf("self presence lost the exact moment: %+v", self)
	}

	// 'always' exception overrides 'nobody' for one person.
	e.do(http.MethodPut, "/v1/privacy/presence", b1.Token, b1.ID,
		map[string]any{"privacy": "nobody", "allow": []string{alice.UserID}, "never": []string{}},
		http.StatusOK, &privacy)
	if len(privacy.Allow) != 1 || privacy.Allow[0] != alice.UserID {
		t.Fatalf("allow list = %+v", privacy.Allow)
	}
	pres = getPresence(t, e, a1, bob.UserID)
	if pres.Status != "online" || pres.LastSeenAt == "" {
		t.Fatalf("always-exception presence = %+v", pres)
	}

	// 'never' exception for the same person: offline even while connected.
	e.do(http.MethodPut, "/v1/privacy/presence", b1.Token, b1.ID,
		map[string]any{"privacy": "all", "allow": []string{}, "never": []string{alice.UserID}},
		http.StatusOK, &privacy)
	pres = getPresence(t, e, a1, bob.UserID)
	if pres.Status != "offline" || pres.LastSeenAt != "" || pres.LastSeenCoarse == "" {
		t.Fatalf("never-exception presence = %+v", pres)
	}

	// 'contacts': not a contact yet -> hidden; after Bob adds Alice -> exact.
	e.do(http.MethodPut, "/v1/privacy/presence", b1.Token, b1.ID,
		map[string]any{"privacy": "contacts", "allow": []string{}, "never": []string{}}, http.StatusOK, nil)
	pres = getPresence(t, e, a1, bob.UserID)
	if pres.Status != "offline" {
		t.Fatalf("contacts-privacy stranger saw %+v", pres)
	}
	e.do(http.MethodPost, "/v1/contacts", b1.Token, b1.ID,
		map[string]any{"user_id": alice.UserID}, http.StatusOK, nil)
	pres = getPresence(t, e, a1, bob.UserID)
	if pres.Status != "online" || pres.LastSeenAt == "" {
		t.Fatalf("contacts-privacy contact saw %+v", pres)
	}

	// Blocking wins over everything, including the target's own 'all'.
	e.do(http.MethodPost, "/v1/blocks/"+alice.UserID, b1.Token, b1.ID, nil, http.StatusOK, nil)
	pres = getPresence(t, e, a1, bob.UserID)
	if pres.Status != "offline" || pres.LastSeenAt != "" || pres.LastSeenCoarse != "" {
		t.Fatalf("blocked presence = %+v", pres)
	}

	// Validation: bad privacy, both lists, self id, unknown account.
	e.do(http.MethodPut, "/v1/privacy/presence", a1.Token, a1.ID,
		map[string]any{"privacy": "friends", "allow": nil, "never": nil}, http.StatusBadRequest, nil)
	e.do(http.MethodPut, "/v1/privacy/presence", a1.Token, a1.ID,
		map[string]any{"privacy": "all", "allow": []string{bob.UserID}, "never": []string{bob.UserID}},
		http.StatusBadRequest, nil)
	e.do(http.MethodPut, "/v1/privacy/presence", a1.Token, a1.ID,
		map[string]any{"privacy": "all", "allow": []string{alice.UserID}, "never": []string{}},
		http.StatusBadRequest, nil)
	e.do(http.MethodPut, "/v1/privacy/presence", a1.Token, a1.ID,
		map[string]any{"privacy": "all", "allow": []string{delivery.NewULID()}, "never": []string{}},
		http.StatusBadRequest, nil)

	// Unknown target and unauthenticated access.
	e.do(http.MethodGet, "/v1/users/"+delivery.NewULID()+"/presence", a1.Token, a1.ID, nil,
		http.StatusNotFound, nil)
	e.do(http.MethodGet, "/v1/privacy/presence", "", "", nil, http.StatusUnauthorized, nil)
}

// --- e2e: realtime typing + presence broadcast -----------------------------

func TestPresenceWSRealtimeTyping(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	carol := e.register("carol")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	c1 := e.login(carol, delivery.NewULID(), "Carol iPhone")

	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a1.Token, a1.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)

	// Alice first, then Bob: Bob's connect must reach Alice as a filtered
	// presence event.
	aliceClient := dialPresenceWS(t, e, a1)
	defer aliceClient.close()
	bobClient := dialPresenceWS(t, e, b1)
	defer bobClient.close()

	online := aliceClient.waitFrame(t, "presence", 5*time.Second)
	if online["user_id"] != bob.UserID || online["status"] != "online" {
		t.Fatalf("bob online event = %+v", online)
	}
	if online["last_seen_at"] == nil || online["last_seen_at"] == "" {
		t.Fatalf("privacy=all online event lacks last_seen_at: %+v", online)
	}

	// Typing from Bob reaches Alice with a 6s expiry and is not a message.
	sentAt := time.Now()
	bobClient.write(t, map[string]any{"type": "typing", "chat_id": chat.ID, "kind": "text"})
	typing := aliceClient.waitFrame(t, "typing", 5*time.Second)
	if typing["user_id"] != bob.UserID || typing["chat_id"] != chat.ID || typing["kind"] != "text" {
		t.Fatalf("typing event = %+v", typing)
	}
	expiresRaw, _ := typing["expires_at"].(string)
	expiresAt, err := time.Parse(time.RFC3339, expiresRaw)
	if err != nil {
		t.Fatalf("expires_at is not RFC3339: %q", expiresRaw)
	}
	if ttl := expiresAt.Sub(sentAt); ttl < 4*time.Second || ttl > 7*time.Second {
		t.Fatalf("typing ttl = %v, want ~6s", ttl)
	}

	// Non-persistence: typing never creates a message or an outbox row.
	assertChatIsEmpty(t, e, chat.ID)

	// Repeating the same kind inside the window is deduplicated; a ping still
	// gets its pong, which proves the socket stays healthy.
	bobClient.write(t, map[string]any{"type": "typing", "chat_id": chat.ID, "kind": "text"})
	aliceClient.expectNoFrame(t, "typing", 300*time.Millisecond)
	bobClient.write(t, map[string]any{"type": "presence_ping"})
	pong := bobClient.waitFrame(t, "presence_pong", 5*time.Second)
	if pong["server_time"] == nil || pong["server_time"] == "" {
		t.Fatalf("pong without server_time: %+v", pong)
	}

	// Typing flows the other way too.
	aliceClient.write(t, map[string]any{"type": "typing", "chat_id": chat.ID, "kind": "voice"})
	back := bobClient.waitFrame(t, "typing", 5*time.Second)
	if back["user_id"] != alice.UserID || back["kind"] != "voice" {
		t.Fatalf("reverse typing event = %+v", back)
	}

	// A non-member cannot inject typing into the chat.
	carolClient := dialPresenceWS(t, e, c1)
	defer carolClient.close()
	carolClient.write(t, map[string]any{"type": "typing", "chat_id": chat.ID, "kind": "text"})
	rejected := carolClient.waitFrame(t, "error", 5*time.Second)
	if rejected["code"] != "forbidden" {
		t.Fatalf("non-member typing error = %+v", rejected)
	}
	// Unknown kind is rejected as well.
	carolClient.write(t, map[string]any{"type": "typing", "chat_id": chat.ID, "kind": "video"})
	badKind := carolClient.waitFrame(t, "error", 5*time.Second)
	if badKind["code"] != "invalid_kind" {
		t.Fatalf("bad-kind error = %+v", badKind)
	}
	assertChatIsEmpty(t, e, chat.ID)

	// Disconnect publishes offline to the chat peer.
	bobClient.close()
	offline := aliceClient.waitFrame(t, "presence", 5*time.Second)
	if offline["user_id"] != bob.UserID || offline["status"] != "offline" {
		t.Fatalf("bob offline event = %+v", offline)
	}
	pres := getPresence(t, e, a1, bob.UserID)
	if pres.Status != "offline" || pres.LastSeenAt == "" {
		t.Fatalf("bob after disconnect = %+v", pres)
	}
}

func assertChatIsEmpty(t *testing.T, e *env, chatID string) {
	t.Helper()
	var messages, outbox int
	if err := e.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM messages WHERE chat_id = $1`, chatID).Scan(&messages); err != nil {
		t.Fatal(err)
	}
	if err := e.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM device_outbox WHERE chat_id = $1`, chatID).Scan(&outbox); err != nil {
		t.Fatal(err)
	}
	if messages != 0 || outbox != 0 {
		t.Fatalf("ephemeral traffic leaked into storage: messages=%d outbox=%d", messages, outbox)
	}
}

// --- e2e: realtime presence respects privacy ------------------------------

func TestPresenceBroadcastRespectsPrivacy(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")

	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a1.Token, a1.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)

	aliceClient := dialPresenceWS(t, e, a1)
	defer aliceClient.close()

	// 'nobody': the broadcast says online but carries only a coarse bucket.
	e.do(http.MethodPut, "/v1/privacy/presence", b1.Token, b1.ID,
		map[string]any{"privacy": "nobody", "allow": []string{}, "never": []string{}}, http.StatusOK, nil)
	bobClient := dialPresenceWS(t, e, b1)
	online := aliceClient.waitFrame(t, "presence", 5*time.Second)
	if online["user_id"] != bob.UserID || online["status"] != "online" {
		t.Fatalf("nobody broadcast = %+v", online)
	}
	if _, hasExact := online["last_seen_at"]; hasExact {
		t.Fatalf("nobody broadcast leaked an exact last seen: %+v", online)
	}
	if online["last_seen_coarse"] != presenceCoarseRecently {
		t.Fatalf("nobody broadcast coarse bucket = %+v", online["last_seen_coarse"])
	}
	bobClient.close()
	offline := aliceClient.waitFrame(t, "presence", 5*time.Second)
	if offline["user_id"] != bob.UserID || offline["status"] != "offline" {
		t.Fatalf("nobody offline broadcast = %+v", offline)
	}
	if _, hasExact := offline["last_seen_at"]; hasExact {
		t.Fatalf("nobody offline broadcast leaked an exact last seen: %+v", offline)
	}

	// A 'never' exception about Alice filters even the online transition: she
	// is told "offline" and gets a bucket, never the exact moment.
	e.do(http.MethodPut, "/v1/privacy/presence", b1.Token, b1.ID,
		map[string]any{"privacy": "all", "allow": []string{}, "never": []string{alice.UserID}},
		http.StatusOK, nil)
	bobAgain := dialPresenceWS(t, e, b1)
	defer bobAgain.close()
	hidden := aliceClient.waitFrame(t, "presence", 5*time.Second)
	if hidden["user_id"] != bob.UserID || hidden["status"] != "offline" {
		t.Fatalf("never broadcast = %+v", hidden)
	}
	if _, hasExact := hidden["last_seen_at"]; hasExact {
		t.Fatalf("never broadcast leaked an exact last seen: %+v", hidden)
	}
	if hidden["last_seen_coarse"] == "" || hidden["last_seen_coarse"] == nil {
		t.Fatalf("never broadcast lost the coarse bucket: %+v", hidden)
	}
}

// --- e2e: heartbeat timeout marks the account offline ----------------------

func TestPresenceWSIdleTimeout(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")

	// Shorten the heartbeat window for the test: Bob will stay silent.
	e.srv.presence.SetIdleTimeout(300 * time.Millisecond)
	bobClient := dialPresenceWS(t, e, b1)
	// The server must close a silent socket after roughly one idle window.
	select {
	case <-bobClient.errs:
	case <-time.After(5 * time.Second):
		t.Fatal("silent presence socket stayed open past the heartbeat timeout")
	}
	waitPresenceStatus(t, e, a1, bob.UserID, "offline", 5*time.Second)
	pres := getPresence(t, e, a1, bob.UserID)
	if pres.LastSeenAt == "" {
		t.Fatalf("timed-out socket did not persist last_seen_at: %+v", pres)
	}
}

// --- e2e: MLS commit serialization ----------------------------------------

func TestMLSCommitSerializationAndIdempotency(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	a2 := e.login(alice, delivery.NewULID(), "Alice iPad")
	e.login(bob, delivery.NewULID(), "Bob iPhone")

	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a1.Token, a1.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)

	commitBody := func(clientMsgID, tag string) map[string]any {
		return map[string]any{"client_msg_id": clientMsgID, "type": "mls_commit",
			"payload": map[string]any{"ciphertext_hex": tag}}
	}

	// Idempotent replay: the same client_msg_id twice writes one commit.
	firstID := newClientMsgID()
	var first struct {
		MessageID string `json:"message_id"`
		Duplicate bool   `json:"duplicate"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID,
		commitBody(firstID, "aa01"), http.StatusCreated, &first)
	var second struct {
		MessageID string `json:"message_id"`
		Duplicate bool   `json:"duplicate"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID,
		commitBody(firstID, "aa01"), http.StatusOK, &second)
	if !second.Duplicate || second.MessageID != first.MessageID {
		t.Fatalf("idempotent replay = %+v (first %+v)", second, first)
	}

	// Concurrent commits from two devices of the same account: the advisory
	// lock serializes them, so every one gets a distinct chat_seq and none
	// fails with a 500.
	const concurrent = 2
	type result struct {
		status int
		body   []byte
	}
	results := make(chan result, concurrent)
	var wg sync.WaitGroup
	for i := 0; i < concurrent; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			dev := a1
			if i%2 == 1 {
				dev = a2
			}
			body := commitBody(newClientMsgID(), string(rune('b'+i)))
			status, raw := rawJSONRequest(t, e, http.MethodPost,
				"/v1/chats/"+chat.ID+"/messages", dev.Token, dev.ID, body)
			results <- result{status: status, body: raw}
		}(i)
	}
	wg.Wait()
	close(results)
	for res := range results {
		if res.status != http.StatusCreated {
			t.Fatalf("concurrent commit status = %d body=%s", res.status, res.body)
		}
	}
	var commits, distinctSeq int
	if err := e.pool.QueryRow(context.Background(),
		`SELECT count(*), count(DISTINCT chat_seq) FROM messages WHERE chat_id = $1 AND type = 'mls_commit'`,
		chat.ID).Scan(&commits, &distinctSeq); err != nil {
		t.Fatal(err)
	}
	if commits != 1+concurrent || distinctSeq != commits {
		t.Fatalf("commit rows = %d, distinct seq = %d", commits, distinctSeq)
	}

	// A held advisory lock makes one send wait and fail cleanly with 409
	// instead of racing; retrying with the same client_msg_id then succeeds.
	ctx := context.Background()
	lockTx, err := e.pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lockTx.Rollback(ctx) }()
	if _, err := lockTx.Exec(ctx,
		`SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, chat.ID); err != nil {
		t.Fatalf("hold advisory lock: %v", err)
	}
	previousTimeout := mlsCommitLockTimeout
	mlsCommitLockTimeout = 200 * time.Millisecond
	conflictID := newClientMsgID()
	status, raw := rawJSONRequest(t, e, http.MethodPost,
		"/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID, commitBody(conflictID, "cc01"))
	if status != http.StatusConflict {
		t.Fatalf("locked commit status = %d body=%s", status, raw)
	}
	if err := lockTx.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	mlsCommitLockTimeout = previousTimeout
	status, raw = rawJSONRequest(t, e, http.MethodPost,
		"/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID, commitBody(conflictID, "cc01"))
	if status != http.StatusCreated {
		t.Fatalf("retried commit status = %d body=%s", status, raw)
	}
	// The never-applied commit was written exactly once after the retry.
	if err := e.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM messages WHERE chat_id = $1 AND client_msg_id = $2`,
		chat.ID, conflictID).Scan(&commits); err != nil {
		t.Fatal(err)
	}
	if commits != 1 {
		t.Fatalf("retried commit rows = %d", commits)
	}
}

// rawJSONRequest performs one authenticated request and reports the status and
// body without failing the test, so it is safe to call from goroutines.
func rawJSONRequest(t *testing.T, e *env, method, path, token, deviceID string, body any) (int, []byte) {
	t.Helper()
	raw, err := json.Marshal(body)
	if err != nil {
		return 0, []byte(err.Error())
	}
	req, err := http.NewRequest(method, e.http.URL+path, strings.NewReader(string(raw)))
	if err != nil {
		return 0, []byte(err.Error())
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Device-Id", deviceID)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, []byte(err.Error())
	}
	defer resp.Body.Close()
	out, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, out
}
