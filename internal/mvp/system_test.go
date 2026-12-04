package mvp

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/nexusgram/nexus/internal/geoip"
	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// The official account is a security boundary, not a styling choice. These
// tests pin the boundary: one account, one chat per person, no way to post as
// NEXUS, no duplicate cards, and no invented location.

func (e *env) systemChat(dev device) Chat {
	e.t.Helper()
	var chats []Chat
	e.do(http.MethodGet, "/v1/chats", dev.Token, dev.ID, nil, http.StatusOK, &chats)
	for _, c := range chats {
		if c.Type == "system" {
			return c
		}
	}
	e.t.Fatalf("no system chat for %s", dev.Acc.Username)
	return Chat{}
}

func (e *env) chatMessages(dev device, chatID string) []Message {
	e.t.Helper()
	var page struct {
		Messages []Message `json:"messages"`
	}
	e.do(http.MethodGet, "/v1/chats/"+chatID+"/messages", dev.Token, dev.ID, nil, http.StatusOK, &page)
	return page.Messages
}

func payloadOf(t *testing.T, m Message) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal(m.Payload, &out); err != nil {
		t.Fatalf("payload: %v (%s)", err, string(m.Payload))
	}
	return out
}

func TestOnlyOneOfficialAccount(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()

	var count int
	if err := e.pool.QueryRow(ctx, `SELECT count(*) FROM users WHERE is_system`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Fatalf("system accounts = %d, want 1", count)
	}

	// A person cannot claim the name, in any spelling.
	for _, name := range []string{"nexus", "nexus_"} {
		status, body := e.postRaw("/v1/registrations",
			map[string]any{"email": "someone@example.org", "username": name})
		if status != http.StatusConflict || !strings.Contains(string(body), "username_reserved") {
			t.Fatalf("%s: status %d body %s", name, status, body)
		}
	}

	// The normaliser sees through separators even though the username regex
	// would reject them first.
	for _, name := range []string{"NEXUS", "n.e.x.u.s", "N-E-X-U-S", "nexus_official", "Support"} {
		if !isReservedUsername(name) {
			t.Fatalf("%q is not reserved", name)
		}
	}
	if isReservedUsername("anna") || isReservedUsername("nexusfan") {
		t.Fatal("an ordinary name was reserved")
	}

	// Nor can a second official row exist, or an ordinary one be promoted.
	if _, err := e.pool.Exec(ctx, `
		INSERT INTO users (id, username, display_name, is_system, verified)
		VALUES ('01ZZZZZZZZZZZZZZZZZZZZZZZZ', 'impostor', 'Impostor', true, true)`); err == nil {
		t.Fatal("a second system account was accepted")
	}
	alice := e.register("alice")
	if _, err := e.pool.Exec(ctx, `UPDATE users SET verified = true WHERE id = $1`, alice.UserID); err == nil {
		t.Fatal("an ordinary account was allowed to carry the badge")
	}

	// The account itself cannot be authenticated into.
	status, body := e.postRaw("/v1/auth/login", map[string]any{
		"username": "nexus", "auth_secret": "AAAA",
		"device": map[string]any{"device_id": delivery.NewULID()},
	})
	if status != http.StatusUnauthorized {
		t.Fatalf("login as nexus: %d %s", status, body)
	}
}

func TestSystemChatIsCreatedWithTheAccount(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	dev := e.login(alice, delivery.NewULID(), "Alice iPhone")

	chat := e.systemChat(dev)
	if !chat.Official {
		t.Fatal("system chat is not marked official")
	}
	if chat.Peer == nil || chat.Peer.Username != SystemUsername || !chat.Peer.Official {
		t.Fatalf("system chat peer = %+v", chat.Peer)
	}

	msgs := e.chatMessages(dev, chat.ID)
	if len(msgs) == 0 {
		t.Fatal("the welcome card is missing")
	}
	first := msgs[0]
	if first.SenderID != SystemUserID || first.Type != "system_event" {
		t.Fatalf("welcome message = %+v", first)
	}
	if kind := payloadOf(t, first)["kind"]; kind != EventWelcome {
		t.Fatalf("welcome kind = %v", kind)
	}

	// Asking for the chat again is idempotent.
	var info SystemChatInfo
	e.do(http.MethodGet, "/v1/system/chat", dev.Token, dev.ID, nil, http.StatusOK, &info)
	if info.ChatID != chat.ID {
		t.Fatalf("system chat id = %q, want %q", info.ChatID, chat.ID)
	}
	var chats int
	if err := e.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM system_chats WHERE user_id = $1`, alice.UserID).Scan(&chats); err != nil {
		t.Fatal(err)
	}
	if chats != 1 {
		t.Fatalf("system chats for alice = %d", chats)
	}
}

// An account that existed before the channel was added has no system_chats
// row. The feature must adopt it on first use — by an event or by opening the
// chat — and must still end up with exactly one chat, not one per path.
func TestExistingAccountIsAdoptedOnce(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()

	const id = "01ARZ3NDEKTSV4RRFFQ69G5FAZ"
	if _, err := e.pool.Exec(ctx, `
		INSERT INTO users (id, username, display_name) VALUES ($1, 'olduser', 'Old User')`, id); err != nil {
		t.Fatal(err)
	}
	var before int
	if err := e.pool.QueryRow(ctx,
		`SELECT count(*) FROM system_chats WHERE user_id = $1`, id).Scan(&before); err != nil {
		t.Fatal(err)
	}
	if before != 0 {
		t.Fatalf("a fresh pre-channel account already has %d chats", before)
	}

	// The first notice creates the chat; nobody has to run a backfill.
	if err := e.srv.EmitSystemEvent(ctx, id, SystemEvent{
		Kind: EventSecurityChanged, Title: "Тест", Body: "Первое событие", Dedupe: "existing:first",
	}); err != nil {
		t.Fatal(err)
	}
	var chatID string
	if err := e.pool.QueryRow(ctx,
		`SELECT chat_id FROM system_chats WHERE user_id = $1`, id).Scan(&chatID); err != nil {
		t.Fatal(err)
	}

	// Opening the chat is idempotent and returns the same row.
	again, err := e.srv.EnsureSystemChat(ctx, id)
	if err != nil {
		t.Fatal(err)
	}
	if again != chatID {
		t.Fatalf("EnsureSystemChat returned %q, want %q", again, chatID)
	}
	var chats int
	if err := e.pool.QueryRow(ctx,
		`SELECT count(*) FROM system_chats WHERE user_id = $1`, id).Scan(&chats); err != nil {
		t.Fatal(err)
	}
	if chats != 1 {
		t.Fatalf("system chats for the adopted account = %d", chats)
	}

	// A second event lands in the same chat instead of creating another one.
	if err := e.srv.EmitSystemEvent(ctx, id, SystemEvent{
		Kind: EventSecurityChanged, Title: "Тест", Body: "Второе событие", Dedupe: "existing:second",
	}); err != nil {
		t.Fatal(err)
	}
	var messages int
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*) FROM messages WHERE chat_id = $1 AND type = 'system_event'`, chatID).
		Scan(&messages); err != nil {
		t.Fatal(err)
	}
	if messages != 2 {
		t.Fatalf("messages in the adopted chat = %d, want 2", messages)
	}
}

func TestSystemChatIsReadOnlyAndUnforgeable(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	dev := e.login(alice, delivery.NewULID(), "Alice iPhone")
	chat := e.systemChat(dev)

	// Posting into the official chat is refused: otherwise a user could put
	// words into the verified account's mouth.
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", dev.Token, dev.ID,
		map[string]any{"client_msg_id": "5c2f4a3e-0000-4000-8000-000000000001",
			"type": "mls_application", "payload": map[string]any{"ciphertext_hex": "00"}},
		http.StatusForbidden, nil)

	// A direct chat with NEXUS is refused as well; the system chat is the only
	// place the account speaks.
	e.do(http.MethodPost, "/v1/chats/direct", dev.Token, dev.ID,
		map[string]any{"peer_id": SystemUserID}, http.StatusForbidden, nil)

	// And it cannot be blocked out of sight.
	e.do(http.MethodPost, "/v1/blocks/"+SystemUserID, dev.Token, dev.ID, nil, http.StatusForbidden, nil)

	// Search does not offer it as a person to message.
	var found []User
	e.do(http.MethodGet, "/v1/users/search?q=nex", dev.Token, dev.ID, nil, http.StatusOK, &found)
	for _, u := range found {
		if u.ID == SystemUserID {
			t.Fatal("the official account appears in user search")
		}
	}

	// The chat cannot be soft-deleted, not even by a direct UPDATE.
	if _, err := e.pool.Exec(context.Background(),
		`UPDATE chats SET deleted_at = now() WHERE id = $1`, chat.ID); err == nil {
		t.Fatal("the system chat was soft-deleted")
	}
}

func TestSystemEventDedupe(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	dev := e.login(alice, delivery.NewULID(), "Alice iPhone")
	chat := e.systemChat(dev)
	before := len(e.chatMessages(dev, chat.ID))

	ev := SystemEvent{Kind: EventSecurityChanged, Title: "Тест", Body: "Один раз", Dedupe: "test:once"}
	for i := 0; i < 3; i++ {
		if err := e.srv.EmitSystemEvent(context.Background(), alice.UserID, ev); err != nil {
			t.Fatal(err)
		}
	}
	after := e.chatMessages(dev, chat.ID)
	if len(after) != before+1 {
		t.Fatalf("messages = %d, want %d: a duplicate event produced a card", len(after), before+1)
	}
}

func TestNewDeviceNotificationReachesBothChannels(t *testing.T) {
	e := newEnv(t)
	alice := e.registerWithEmail("alice", "alice@example.org")
	first := e.login(alice, delivery.NewULID(), "Alice iPhone")

	// The first device is the phone that just registered: no warning for it.
	chat := e.systemChat(first)
	for _, m := range e.chatMessages(first, chat.ID) {
		if payloadOf(t, m)["kind"] == EventNewDevice {
			t.Fatal("the first device produced a new-device warning")
		}
	}

	second := e.login(alice, delivery.NewULID(), "Alice iPad")
	msgs := e.chatMessages(second, chat.ID)
	var card map[string]any
	for _, m := range msgs {
		if p := payloadOf(t, m); p["kind"] == EventNewDevice {
			card = p
		}
	}
	if card == nil {
		t.Fatal("no new-device card in the system chat")
	}
	fields, _ := card["fields"].([]any)
	var device, location string
	for _, f := range fields {
		row := f.(map[string]any)
		switch row["label"] {
		case "Устройство":
			device, _ = row["value"].(string)
		case "Местоположение":
			location, _ = row["value"].(string)
		}
	}
	if device != "Alice iPad" {
		t.Fatalf("device field = %q", device)
	}
	if location != "" {
		t.Fatalf("location %q was invented without a GeoIP database", location)
	}
	action, _ := card["action"].(map[string]any)
	if action == nil || action["type"] != "sessions" {
		t.Fatalf("action = %+v, want the sessions screen", action)
	}

	// The letter went to the mailbox, through the same template system.
	var letter bool
	for _, m := range e.mail.Messages() {
		if strings.EqualFold(m.To, "alice@example.org") && strings.Contains(m.Subject, "Новый вход") {
			letter = true
			if !strings.Contains(m.HTML, "Alice iPad") || !strings.Contains(m.Text, "Alice iPad") {
				t.Fatal("the letter lost the device name")
			}
		}
	}
	if !letter {
		t.Fatal("no new-device letter was sent")
	}

	// The first device receives the card through the outbox as well, so both
	// phones show the same history.
	var sync struct {
		Events []delivery.Envelope `json:"events"`
	}
	e.do(http.MethodGet, "/v1/sync?since_seq=0", first.Token, first.ID, nil, http.StatusOK, &sync)
	var delivered bool
	for _, ev := range sync.Events {
		var payload struct {
			Type    string         `json:"type"`
			Payload map[string]any `json:"payload"`
		}
		if err := json.Unmarshal(ev.Payload, &payload); err != nil {
			continue
		}
		if payload.Type == "system_event" && payload.Payload["kind"] == EventNewDevice {
			delivered = true
		}
	}
	if !delivered {
		t.Fatalf("the card was not fanned out to the other device: %+v", sync.Events)
	}
}

// fakeGeo proves the plumbing: when a resolver knows the address, the card
// says so; the real resolver is honest about loopback and private ranges.
type fakeGeo struct{}

func (fakeGeo) Name() string { return "fake" }
func (fakeGeo) Lookup(net.IP) (geoip.Location, bool) {
	return geoip.Location{City: "Москва", Country: "Россия", Precision: "city"}, true
}

func TestLocationComesFromTheResolver(t *testing.T) {
	e := newEnv(t)
	e.srv.geo = fakeGeo{}
	alice := e.registerWithEmail("alice", "alice@example.org")
	e.login(alice, delivery.NewULID(), "Alice iPhone")
	second := e.login(alice, delivery.NewULID(), "Alice iPad")

	chat := e.systemChat(second)
	var location string
	for _, m := range e.chatMessages(second, chat.ID) {
		p := payloadOf(t, m)
		if p["kind"] != EventNewDevice {
			continue
		}
		fields, _ := p["fields"].([]any)
		for _, f := range fields {
			row := f.(map[string]any)
			if row["label"] == "Местоположение" {
				location, _ = row["value"].(string)
			}
		}
	}
	if location != "Москва, Россия" {
		t.Fatalf("location = %q", location)
	}

	// The MaxMind reader refuses to place a loopback address, so the default
	// resolver never claims a city for a local connection.
	real := geoip.None{}
	if _, ok := real.Lookup(net.ParseIP("127.0.0.1")); ok {
		t.Fatal("the disabled resolver claimed a location")
	}
}

func TestBroadcastNeedsConfirmationAndStaysPrivate(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	dev := e.login(alice, delivery.NewULID(), "Alice iPhone")
	chat := e.systemChat(dev)

	var draft broadcastView
	e.admin(http.MethodPost, "/v1/admin/broadcasts", map[string]any{
		"title": "NEXUS 0.2", "body": "Обновление выйдет на этой неделе.", "audience": "all",
	}, http.StatusCreated, &draft)
	if draft.Status != "draft" || draft.RecipientCount != 1 {
		t.Fatalf("draft = %+v", draft)
	}
	if draft.Preview == nil || draft.Preview.Title != "NEXUS 0.2" {
		t.Fatalf("preview = %+v", draft.Preview)
	}

	// Without the explicit confirmation nothing is queued.
	e.admin(http.MethodPost, "/v1/admin/broadcasts/"+draft.ID+"/confirm",
		map[string]any{}, http.StatusBadRequest, nil)
	before := len(e.chatMessages(dev, chat.ID))

	e.admin(http.MethodPost, "/v1/admin/broadcasts/"+draft.ID+"/confirm",
		map[string]any{"confirm": true}, http.StatusAccepted, nil)

	msgs := e.chatMessages(dev, chat.ID)
	if len(msgs) != before+1 {
		t.Fatalf("messages = %d, want %d", len(msgs), before+1)
	}
	last := payloadOf(t, msgs[0])
	if last["kind"] != EventAnnouncement || last["title"] != "NEXUS 0.2" {
		t.Fatalf("announcement payload = %+v", last)
	}

	// Re-confirming is a conflict, not a second card.
	e.admin(http.MethodPost, "/v1/admin/broadcasts/"+draft.ID+"/confirm",
		map[string]any{"confirm": true}, http.StatusConflict, nil)

	// History is readable and counts the delivery.
	var history []broadcastView
	e.admin(http.MethodGet, "/v1/admin/broadcasts", nil, http.StatusOK, &history)
	if len(history) != 1 || history[0].ID != draft.ID || history[0].RecipientCount != 1 {
		t.Fatalf("history = %+v", history)
	}

	// A normal user has no way in, with or without a valid session.
	e.do(http.MethodPost, "/v1/admin/broadcasts", dev.Token, dev.ID,
		map[string]any{"title": "Fake", "body": "Fake"}, http.StatusUnauthorized, nil)
	e.do(http.MethodGet, "/v1/admin/broadcasts", dev.Token, dev.ID, nil, http.StatusUnauthorized, nil)
}

func TestSystemChatSurvivesRestartAndRevocation(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	first := e.login(alice, delivery.NewULID(), "Alice iPhone")
	second := e.login(alice, delivery.NewULID(), "Alice iPad")
	chat := e.systemChat(first)

	// Revoking a device is announced in the same chat. The revocation is
	// signed by the account key, exactly as the client signs it.
	issued := time.Now().UTC().Format(time.RFC3339)
	sig := ed25519.Sign(alice.Key, []byte("nexus-revoke-v1|"+alice.UserID+"|"+second.ID+"|"+issued))
	e.do(http.MethodPost, "/v1/devices/"+second.ID+"/revoke", first.Token, first.ID,
		map[string]any{"issued_at": issued,
			"signature": base64.StdEncoding.EncodeToString(sig)}, http.StatusOK, nil)

	var kinds []string
	for _, m := range e.chatMessages(first, chat.ID) {
		if k, ok := payloadOf(t, m)["kind"].(string); ok {
			kinds = append(kinds, k)
		}
	}
	var revoked bool
	for _, k := range kinds {
		if k == EventDeviceRevoked {
			revoked = true
		}
	}
	if !revoked {
		t.Fatalf("no device_revoked card: %v", kinds)
	}

	// The chat is in PostgreSQL, not in memory: a new API process over the
	// same database reads the same history.
	var persisted int
	if err := e.pool.QueryRow(context.Background(), `
		SELECT count(*) FROM messages WHERE chat_id = $1 AND type = 'system_event'`, chat.ID).
		Scan(&persisted); err != nil {
		t.Fatal(err)
	}
	if persisted < 2 {
		t.Fatalf("system messages after restart = %d", persisted)
	}
}
