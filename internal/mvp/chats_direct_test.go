package mvp

// Lazy direct chat is mostly a client contract (opening a profile must not
// create a chat), but the server side of it is that POST /v1/chats/direct is
// find-or-create and stays idempotent when two devices call it at the same
// time. This test drives the real HTTP handler concurrently from both
// accounts and checks that one pair can never end up with two direct chats.

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"sync"
	"testing"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

func TestConcurrentCreateDirectChatIsIdempotent(t *testing.T) {
	e := newEnv(t)
	alice := e.login(e.register("alice"), delivery.NewULID(), "Alice")
	bob := e.login(e.register("bobby"), delivery.NewULID(), "Bob")

	type result struct {
		id     string
		status int
		err    error
	}
	const workers = 8
	results := make(chan result, workers)
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		dev := alice
		peer := bob.Acc.UserID
		if i%2 == 1 {
			dev = bob
			peer = alice.Acc.UserID
		}
		go func() {
			defer wg.Done()
			<-start
			body, _ := json.Marshal(map[string]any{"peer_id": peer})
			req, _ := http.NewRequest(http.MethodPost, e.http.URL+"/v1/chats/direct", bytes.NewReader(body))
			req.Header.Set("Authorization", "Bearer "+dev.Token)
			req.Header.Set("X-Device-Id", dev.ID)
			req.Header.Set("Content-Type", "application/json")
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				results <- result{err: err}
				return
			}
			defer resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				results <- result{status: resp.StatusCode}
				return
			}
			var chat Chat
			if err := json.NewDecoder(resp.Body).Decode(&chat); err != nil {
				results <- result{err: err}
				return
			}
			results <- result{id: chat.ID, status: resp.StatusCode}
		}()
	}
	close(start)
	wg.Wait()
	close(results)

	ids := map[string]bool{}
	for res := range results {
		if res.err != nil {
			t.Fatalf("concurrent request failed: %v", res.err)
		}
		if res.status != http.StatusOK {
			t.Fatalf("status = %d, want 200", res.status)
		}
		ids[res.id] = true
	}
	if len(ids) != 1 {
		t.Fatalf("concurrent create produced %d direct chats, want 1: %v", len(ids), ids)
	}

	var count int
	if err := e.pool.QueryRow(context.Background(), `
		SELECT count(*) FROM chats c
		WHERE c.type = 'direct' AND c.deleted_at IS NULL
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $1)
		  AND EXISTS (SELECT 1 FROM chat_members m WHERE m.chat_id = c.id AND m.user_id = $2)`,
		alice.Acc.UserID, bob.Acc.UserID).Scan(&count); err != nil {
		t.Fatalf("count direct chats: %v", err)
	}
	if count != 1 {
		t.Fatalf("direct chats between the pair = %d, want 1", count)
	}
}
