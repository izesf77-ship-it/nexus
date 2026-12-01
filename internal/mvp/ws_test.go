package mvp

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// TestWebSocketDelivery covers the ticket-authenticated transport end to end:
// one-time ticket, upgrade, backlog replay, live delivery and ACK.
func TestWebSocketDelivery(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")

	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")

	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a1.Token, a1.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)

	send := func(cipher string) {
		e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a1.Token, a1.ID,
			map[string]any{"client_msg_id": uuid.NewString(), "type": "mls_application",
				"payload": map[string]any{"ciphertext_hex": cipher}}, http.StatusCreated, nil)
	}

	// One message is already waiting in Bob's outbox before he connects.
	send("aa11")

	var ticket struct {
		Ticket    string `json:"ticket"`
		ExpiresIn int    `json:"expires_in"`
	}
	e.do(http.MethodPost, "/v1/ws-ticket", b1.Token, b1.ID, nil, http.StatusOK, &ticket)
	if ticket.Ticket == "" {
		t.Fatal("empty ticket")
	}

	wsURL := "ws" + strings.TrimPrefix(e.http.URL, "http") +
		"/v1/ws?ticket=" + url.QueryEscape(ticket.Ticket) + "&since_seq=0"

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.CloseNow()

	read := func() delivery.Envelope {
		t.Helper()
		for {
			_, data, err := conn.Read(ctx)
			if err != nil {
				t.Fatalf("read: %v", err)
			}
			var frame struct {
				Type  string             `json:"type"`
				Event *delivery.Envelope `json:"event"`
			}
			if err := json.Unmarshal(data, &frame); err != nil {
				t.Fatalf("frame: %v", err)
			}
			if frame.Type == "event" && frame.Event != nil {
				return *frame.Event
			}
			// `ready` and anything else is skipped: the backlog may arrive
			// before the readiness frame.
		}
	}

	// Backlog replay.
	first := read()
	if first.Seq != 1 || first.Type != "message.new" || first.ChatID != chat.ID {
		t.Fatalf("replayed event = %+v", first)
	}

	// Live delivery after the connection is registered.
	send("bb22")
	second := read()
	if second.Seq != 2 || second.Type != "message.new" {
		t.Fatalf("live event = %+v", second)
	}

	// ACK both; a second sync must come back empty.
	if err := conn.Write(ctx, websocket.MessageText, []byte(`{"type":"ack","seq":2}`)); err != nil {
		t.Fatalf("ack write: %v", err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for {
		var sync struct {
			Events []delivery.Envelope `json:"events"`
		}
		e.do(http.MethodGet, "/v1/sync?since_seq=0", b1.Token, b1.ID, nil, http.StatusOK, &sync)
		if len(sync.Events) == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("events were not acked: %+v", sync.Events)
		}
		time.Sleep(50 * time.Millisecond)
	}

	// A ticket is single use.
	if _, _, err := websocket.Dial(ctx, wsURL, nil); err == nil {
		t.Fatal("reused ticket was accepted")
	}

	// A missing ticket is rejected before the upgrade.
	resp, err := http.Get(e.http.URL + "/v1/ws")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("no ticket: status %d", resp.StatusCode)
	}
}
