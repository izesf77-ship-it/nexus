package mvp

import (
	"testing"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

func TestOutgoingTimerScopeAndDeletion(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)
	before := sendText(e, alice, chat.ID, "aa11")
	other := e.login(e.register("another"), delivery.NewULID(), "other")
	path := "/v1/chats/" + chat.ID + "/outgoing-timer"
	var value struct{ Days int }
	e.do("GET", path, other.Token, other.ID, nil, 403, nil)
	e.do("PUT", path, alice.Token, alice.ID, map[string]int{"days": 2}, 400, nil)
	e.do("PUT", path, alice.Token, alice.ID, map[string]int{"days": 7}, 200, &value)
	if value.Days != 7 {
		t.Fatal(value)
	}
	e.do("GET", path, bob.Token, bob.ID, nil, 200, &value)
	if value.Days != 0 {
		t.Fatal("timer leaked to peer")
	}
	due := sendText(e, alice, chat.ID, "bb22")
	peer := sendText(e, bob, chat.ID, "cc33")
	e.do("PUT", path, alice.Token, alice.ID, map[string]int{"days": 0}, 200, &value)
	after := sendText(e, alice, chat.ID, "dd44")
	ctx := t.Context()
	if ok, err := e.srv.expireNext(ctx); ok || err != nil {
		t.Fatal("early expiry", err)
	}
	if _, err := e.pool.Exec(ctx, "UPDATE nexus_message_expiry SET due_at=now()-interval '1 second'"); err != nil {
		t.Fatal(err)
	}
	if ok, err := e.srv.expireNext(ctx); !ok || err != nil {
		t.Fatal("expiry failed", err)
	}
	if ok, err := e.srv.expireNext(ctx); ok || err != nil {
		t.Fatal("unexpected second expiry", err)
	}
	for _, m := range []Message{before, due, peer, after} {
		var deleted bool
		err := e.pool.QueryRow(ctx, "SELECT deleted_at IS NOT NULL FROM messages WHERE id=$1", m.ID).Scan(&deleted)
		if err != nil || deleted != (m.ID == due.ID) {
			t.Fatal("wrong message expired", err)
		}
	}
}
