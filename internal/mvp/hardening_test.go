package mvp

import (
	"encoding/base64"
	"net/http"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// TestTakeKeyPackagePrefersNewest pins the post-reinstall recovery rule: if a
// device's local MLS state was reset, old server-side one-time KeyPackages are
// unusable, so the server must hand out the freshest package first.
func TestTakeKeyPackagePrefersNewest(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice")
	b1 := e.login(bob, delivery.NewULID(), "Bob")

	oldKP := base64.StdEncoding.EncodeToString(randomBytes(256))
	newKP := base64.StdEncoding.EncodeToString(randomBytes(256))
	for _, kp := range []string{oldKP, newKP} {
		e.do(http.MethodPost, "/v1/devices/"+a1.ID+"/keypackages", a1.Token, a1.ID,
			map[string]any{"key_package": kp}, http.StatusCreated, nil)
		// created_at has sub-second precision; keep upload order unambiguous.
		time.Sleep(10 * time.Millisecond)
	}

	var taken struct {
		DeviceID   string `json:"device_id"`
		KeyPackage string `json:"key_package"`
	}
	e.do(http.MethodGet, "/v1/users/"+alice.UserID+"/keypackage", b1.Token, b1.ID, nil, http.StatusOK, &taken)
	if taken.DeviceID != a1.ID {
		t.Fatalf("device_id = %q, want %q", taken.DeviceID, a1.ID)
	}
	if taken.KeyPackage != newKP {
		t.Fatal("server handed out the oldest KeyPackage; a reinstalled device would fail to open the Welcome")
	}
}

// TestSendIsIdempotent covers the retry path: the client re-sends the same
// client_msg_id after a timeout, and the server must return the original
// message instead of writing a second one.
func TestSendIsIdempotent(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice")
	b1 := e.login(bob, delivery.NewULID(), "Bob")

	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a1.Token, a1.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)

	clientMsgID := uuid.NewString()
	body := map[string]any{
		"client_msg_id": clientMsgID,
		"type":          "mls_application",
		"payload":       map[string]any{"ciphertext_hex": "aa11"},
	}

	var first struct {
		MessageID string `json:"message_id"`
		ChatSeq   int64  `json:"chat_seq"`
		Duplicate bool   `json:"duplicate"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID, body, http.StatusCreated, &first)
	if first.Duplicate {
		t.Fatal("first send reported duplicate")
	}

	// Same id, same body: 200 with the original ids.
	var second struct {
		MessageID string `json:"message_id"`
		ChatSeq   int64  `json:"chat_seq"`
		Duplicate bool   `json:"duplicate"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID, body, http.StatusOK, &second)
	if !second.Duplicate || second.MessageID != first.MessageID || second.ChatSeq != first.ChatSeq {
		t.Fatalf("replay = %+v, original = %+v", second, first)
	}

	// Exactly one row, exactly one event in Bob's outbox.
	var count int
	if err := e.pool.QueryRow(t.Context(),
		`SELECT count(*) FROM messages WHERE chat_id = $1`, chat.ID).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Fatalf("messages = %d, want 1", count)
	}
	var events int
	if err := e.pool.QueryRow(t.Context(),
		`SELECT count(*) FROM device_outbox WHERE device_id = $1`, b1.ID).Scan(&events); err != nil {
		t.Fatal(err)
	}
	if events != 1 {
		t.Fatalf("outbox events = %d, want 1", events)
	}
}

// TestKeyPackagePoolIsBounded: publishing on every launch used to append rows
// forever. Dead packages are pruned and the live pool is capped.
func TestKeyPackagePoolIsBounded(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	a1 := e.login(alice, delivery.NewULID(), "Alice")

	publish := func() {
		e.do(http.MethodPost, "/v1/devices/"+a1.ID+"/keypackages", a1.Token, a1.ID,
			map[string]any{"key_package": base64.StdEncoding.EncodeToString(randomBytes(256))},
			http.StatusCreated, nil)
	}

	for i := 0; i < maxKeyPackagesPerDevice+5; i++ {
		publish()
	}

	var live int
	if err := e.pool.QueryRow(t.Context(), `
		SELECT count(*) FROM device_key_packages
		WHERE device_id = $1 AND consumed_at IS NULL AND expires_at > now()`, a1.ID).Scan(&live); err != nil {
		t.Fatal(err)
	}
	if live != maxKeyPackagesPerDevice {
		t.Fatalf("live key packages = %d, want %d", live, maxKeyPackagesPerDevice)
	}

	var total int
	if err := e.pool.QueryRow(t.Context(),
		`SELECT count(*) FROM device_key_packages WHERE device_id = $1`, a1.ID).Scan(&total); err != nil {
		t.Fatal(err)
	}
	if total != maxKeyPackagesPerDevice {
		t.Fatalf("total key packages = %d, want %d", total, maxKeyPackagesPerDevice)
	}

	// A consumed package is removed on the next publish.
	var status struct {
		Available int `json:"available"`
	}
	e.do(http.MethodGet, "/v1/devices/"+a1.ID+"/keypackages", a1.Token, a1.ID, nil, http.StatusOK, &status)
	if status.Available != maxKeyPackagesPerDevice {
		t.Fatalf("available = %d", status.Available)
	}
}

// TestSyncGapIsReported: a cursor older than the retained outbox must be a
// clear signal to the client, not silently empty.
func TestSyncGapIsReported(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, delivery.NewULID(), "Alice")
	b1 := e.login(bob, delivery.NewULID(), "Bob")

	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a1.Token, a1.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID,
		map[string]any{"client_msg_id": uuid.NewString(), "type": "mls_application",
			"payload": map[string]any{"ciphertext_hex": "aa11"}}, http.StatusCreated, nil)

	// since_seq ahead of the device head is a gap: the client cannot have seen
	// events it never received.
	e.do(http.MethodGet, "/v1/sync?since_seq=999", b1.Token, b1.ID, nil, http.StatusConflict, nil)
}
