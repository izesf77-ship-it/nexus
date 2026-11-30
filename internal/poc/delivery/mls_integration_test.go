package delivery

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

type mlsFixture struct {
	GroupIDHex    string `json:"group_id_hex"`
	PlaintextHex  string `json:"plaintext_hex"`
	CiphertextHex string `json:"ciphertext_hex"`
	WelcomeHex    string `json:"welcome_hex"`
	CommitHex     string `json:"commit_hex"`
}

// TestMLSCiphertextIsOpaqueTransport proves the integration contract: the Go
// server routes a real OpenMLS ciphertext produced by crates/nexus-crypto
// without being able to interpret it, and delivers the exact bytes.
func TestMLSCiphertextIsOpaqueTransport(t *testing.T) {
	raw, err := os.ReadFile("../../../testdata/mls_fixture.json")
	if err != nil {
		t.Fatalf("fixture: %v", err)
	}
	var fx mlsFixture
	if err := json.Unmarshal(raw, &fx); err != nil {
		t.Fatalf("fixture json: %v", err)
	}
	if _, err := hex.DecodeString(fx.CiphertextHex); err != nil {
		t.Fatalf("ciphertext hex: %v", err)
	}

	h := newHarness(t)
	alice, bob, chatID := h.seedChat()
	ws := h.dial(bob.Token, bob.DeviceID, 0)

	body, _ := json.Marshal(map[string]any{
		"client_msg_id": "11111111-1111-4111-8111-111111111111",
		"type":          "mls_application",
		"payload": map[string]any{
			"group_id_hex":   fx.GroupIDHex,
			"ciphertext_hex": fx.CiphertextHex,
			"content_type":   "application",
			"epoch":          1,
			"suite":          "MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519",
		},
	})
	req, _ := http.NewRequest(http.MethodPost, h.srv.URL+"/poc/v1/chats/"+chatID+"/messages", strings.NewReader(string(body)))
	req.Header.Set("Authorization", "Bearer "+alice.Token)
	req.Header.Set("X-Device-Id", alice.DeviceID)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("send: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("status = %d", resp.StatusCode)
	}

	d := NewDispatcher(h.store, h.hub, slog.Default())
	if _, err := d.DispatchOnce(context.Background()); err != nil {
		t.Fatalf("dispatch: %v", err)
	}
	ev, ok := ws.next(3 * time.Second)
	if !ok {
		t.Fatal("no MLS event delivered")
	}

	var delivered struct {
		MessageID string `json:"message_id"`
		Payload   struct {
			GroupID     string `json:"group_id_hex"`
			Ciphertext  string `json:"ciphertext_hex"`
			ContentType string `json:"content_type"`
		} `json:"payload"`
	}
	if err := json.Unmarshal(ev.Payload, &delivered); err != nil {
		t.Fatalf("payload: %v", err)
	}
	if delivered.Payload.Ciphertext != fx.CiphertextHex {
		t.Fatal("ciphertext changed in transit")
	}
	if delivered.Payload.GroupID != fx.GroupIDHex {
		t.Fatal("group id changed in transit")
	}

	// The server stores bytes only: the MLS plaintext must not appear in the DB.
	plaintext, _ := hex.DecodeString(fx.PlaintextHex)
	var stored string
	if err := h.pool.QueryRow(context.Background(),
		`SELECT payload::text FROM messages WHERE id = $1`, delivered.MessageID).Scan(&stored); err != nil {
		t.Fatalf("stored payload: %v", err)
	}
	if strings.Contains(stored, string(plaintext)) {
		t.Fatal("plaintext found in server storage")
	}
}
