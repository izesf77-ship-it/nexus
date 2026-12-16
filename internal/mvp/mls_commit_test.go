package mvp

// Direct-chat MLS bootstrap guard.
//
// A direct chat is materialized lazily; both sides can try to create the MLS
// group. If the non-creator sends its own epoch-1 commit (its own Welcome)
// before processing the creator's Welcome, the devices end up in two
// independent groups. The server cannot read the MLS payload, so it enforces
// the only rule it can: the first non-deleted mls_commit of a direct chat must
// come from the chat's created_by. After that commit exists, either member may
// commit again (roster changes). Group chats are not restricted.
//
// The tests below pin:
//   - the creator's first commit is accepted, stored and idempotent on replay;
//   - the non-creator's first commit gets 409 group_bootstrap_pending and
//     leaves no message row, no chat-seq bump and no outbox row; replaying that
//     rejected request (same client_msg_id) is still 409 and still writes
//     nothing;
//   - after the first commit exists, a non-creator commit is accepted;
//   - two concurrent initial commits (creator + non-creator) yield exactly one
//     accepted commit (the creator's) and one 409, regardless of which one
//     takes the advisory lock first;
//   - a group chat's first commit is not restricted to its creator;
//   - a legacy direct chat with NULL created_by is not wedged (no guard);
//   - created_by is present in the Chat JSON of list, create and PATCH.
//
// There is no GET /v1/chats/{id} handler in this tree; loadChat is exercised
// through the create and PATCH responses, and ListChats through GET /v1/chats.

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

func mlsCommitBody(clientMsgID, tag string) map[string]any {
	return map[string]any{
		"client_msg_id": clientMsgID,
		"type":          "mls_commit",
		"payload":       map[string]any{"ciphertext_hex": tag},
	}
}

func TestDirectChatFirstCommitOnlyFromCreator(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)
	if chat.CreatedBy != alice.UserID {
		t.Fatalf("create response created_by = %q, want the creator %q", chat.CreatedBy, alice.UserID)
	}
	endpoint := "/v1/chats/" + chat.ID + "/messages"

	// 1. The non-creator's first commit is refused before anything is stored.
	// Rate limiting runs before the guard and is unchanged: the attempt is
	// still counted, but no message, chat_seq bump or outbox row appears.
	nonCreatorBody := mlsCommitBody(newClientMsgID(), "noncreator-first")
	status, raw := rawJSONRequest(t, e, http.MethodPost, endpoint, b1.Token, b1.ID, nonCreatorBody)
	if status != http.StatusConflict {
		t.Fatalf("non-creator first commit: status %d body=%s, want 409", status, raw)
	}
	var apiErr ErrorBody
	if err := json.Unmarshal(raw, &apiErr); err != nil {
		t.Fatalf("decode 409 body %q: %v", raw, err)
	}
	if apiErr.Code != "group_bootstrap_pending" {
		t.Fatalf("non-creator first commit code = %q, want group_bootstrap_pending (body=%s)", apiErr.Code, raw)
	}
	if got := countScalar(t, e, `SELECT count(*) FROM messages WHERE chat_id = $1`, chat.ID); got != 0 {
		t.Fatalf("messages after rejected bootstrap = %d, want 0", got)
	}
	if got := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE chat_id = $1`, chat.ID); got != 0 {
		t.Fatalf("outbox rows after rejected bootstrap = %d, want 0", got)
	}
	if got := countScalar(t, e, `SELECT last_seq FROM chats WHERE id = $1`, chat.ID); got != 0 {
		t.Fatalf("chat last_seq after rejected bootstrap = %d, want 0", got)
	}
	if got := countScalar(t, e, `
		SELECT coalesce(sum(count), 0) FROM usage_counters
		WHERE subject = 'u:' || $1 AND bucket = 'msg:min'`, bob.UserID); got != 1 {
		t.Fatalf("msg:min counter after rejected bootstrap = %d, want 1 (rate limiting unchanged)", got)
	}

	// A replay of the rejected request with the same client_msg_id is still a
	// rejected bootstrap: nothing was stored, so there is no idempotent
	// duplicate to return, and the guard must not have been bypassed.
	status, raw = rawJSONRequest(t, e, http.MethodPost, endpoint, b1.Token, b1.ID, nonCreatorBody)
	if status != http.StatusConflict {
		t.Fatalf("replayed non-creator first commit: status %d body=%s, want 409", status, raw)
	}
	var replayErr ErrorBody
	if err := json.Unmarshal(raw, &replayErr); err != nil {
		t.Fatalf("decode replayed 409 body %q: %v", raw, err)
	}
	if replayErr.Code != "group_bootstrap_pending" {
		t.Fatalf("replayed non-creator first commit code = %q, want group_bootstrap_pending", replayErr.Code)
	}
	if got := countScalar(t, e, `SELECT count(*) FROM messages WHERE chat_id = $1`, chat.ID); got != 0 {
		t.Fatalf("messages after replayed rejection = %d, want 0", got)
	}
	if got := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE chat_id = $1`, chat.ID); got != 0 {
		t.Fatalf("outbox rows after replayed rejection = %d, want 0", got)
	}
	if got := countScalar(t, e, `SELECT last_seq FROM chats WHERE id = $1`, chat.ID); got != 0 {
		t.Fatalf("chat last_seq after replayed rejection = %d, want 0", got)
	}

	// 2. The creator's first commit is accepted and becomes the group bootstrap.
	creatorClientMsgID := newClientMsgID()
	creatorBody := mlsCommitBody(creatorClientMsgID, "creator-first")
	status, raw = rawJSONRequest(t, e, http.MethodPost, endpoint, a1.Token, a1.ID, creatorBody)
	if status != http.StatusCreated {
		t.Fatalf("creator first commit: status %d body=%s, want 201", status, raw)
	}
	var first struct {
		MessageID string `json:"message_id"`
		ChatSeq   int64  `json:"chat_seq"`
		Duplicate bool   `json:"duplicate"`
	}
	if err := json.Unmarshal(raw, &first); err != nil {
		t.Fatalf("decode creator commit: %v", err)
	}
	if first.ChatSeq != 1 || first.MessageID == "" || first.Duplicate {
		t.Fatalf("creator first commit = %+v, want a fresh commit at chat_seq 1", first)
	}
	var sender string
	var seq int64
	if err := e.pool.QueryRow(context.Background(), `
		SELECT sender_id, chat_seq FROM messages
		WHERE chat_id = $1 AND type = 'mls_commit' AND deleted_at IS NULL`, chat.ID).
		Scan(&sender, &seq); err != nil {
		t.Fatalf("read stored first commit: %v", err)
	}
	if sender != alice.UserID || seq != 1 {
		t.Fatalf("stored first commit sender=%s seq=%d, want %s/1", sender, seq, alice.UserID)
	}

	// 3. Idempotency is unchanged: replaying the accepted first commit with the
	// same client_msg_id returns 200 duplicate and writes no second row.
	status, raw = rawJSONRequest(t, e, http.MethodPost, endpoint, a1.Token, a1.ID, creatorBody)
	if status != http.StatusOK {
		t.Fatalf("replayed creator commit: status %d body=%s, want 200", status, raw)
	}
	var replay struct {
		MessageID string `json:"message_id"`
		ChatSeq   int64  `json:"chat_seq"`
		Duplicate bool   `json:"duplicate"`
	}
	if err := json.Unmarshal(raw, &replay); err != nil {
		t.Fatalf("decode replay: %v", err)
	}
	if !replay.Duplicate || replay.MessageID != first.MessageID || replay.ChatSeq != first.ChatSeq {
		t.Fatalf("replay = %+v, want duplicate of %+v", replay, first)
	}
	if got := countScalar(t, e, `
		SELECT count(*) FROM messages
		WHERE chat_id = $1 AND type = 'mls_commit' AND deleted_at IS NULL`, chat.ID); got != 1 {
		t.Fatalf("commits after replay = %d, want 1", got)
	}

	// 4. Once the first commit exists, the non-creator may commit as well
	// (roster changes are not blocked by the bootstrap guard).
	beforeOutbox := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE chat_id = $1`, chat.ID)
	status, raw = rawJSONRequest(t, e, http.MethodPost, endpoint, b1.Token, b1.ID,
		mlsCommitBody(newClientMsgID(), "noncreator-roster-change"))
	if status != http.StatusCreated {
		t.Fatalf("non-creator commit after first commit: status %d body=%s, want 201", status, raw)
	}
	var second struct {
		ChatSeq int64 `json:"chat_seq"`
	}
	if err := json.Unmarshal(raw, &second); err != nil {
		t.Fatalf("decode second commit: %v", err)
	}
	if second.ChatSeq != 2 {
		t.Fatalf("second commit chat_seq = %d, want 2", second.ChatSeq)
	}
	var commits, distinctSeq, nonCreatorCommits int
	if err := e.pool.QueryRow(context.Background(), `
		SELECT count(*), count(DISTINCT chat_seq), count(*) FILTER (WHERE sender_id = $2)
		FROM messages
		WHERE chat_id = $1 AND type = 'mls_commit' AND deleted_at IS NULL`, chat.ID, bob.UserID).
		Scan(&commits, &distinctSeq, &nonCreatorCommits); err != nil {
		t.Fatalf("read commits: %v", err)
	}
	if commits != 2 || distinctSeq != 2 || nonCreatorCommits != 1 {
		t.Fatalf("commits=%d distinct_seq=%d non_creator=%d, want 2/2/1", commits, distinctSeq, nonCreatorCommits)
	}
	// The non-creator's commit fans out to the creator's device as usual.
	if afterOutbox := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE chat_id = $1`, chat.ID); afterOutbox <= beforeOutbox {
		t.Fatalf("outbox rows after non-creator commit = %d, want more than %d", afterOutbox, beforeOutbox)
	}
}

func TestDirectChatConcurrentInitialCommits(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)

	// The guard transaction snapshots before it waits on the chat lock, so
	// both requests must be able to enter the serialized path together. Pin
	// two slots so the test also works when the pool is small.
	e.srv.mlsCommitSlots = make(chan struct{}, 2)
	previousTimeout := mlsCommitLockTimeout
	mlsCommitLockTimeout = 30 * time.Second
	t.Cleanup(func() { mlsCommitLockTimeout = previousTimeout })

	// Hold the per-chat advisory lock on a separate connection. Both requests
	// queue behind it after starting their guard transactions (and taking
	// their snapshots). When the gate is released, PostgreSQL grants the lock
	// in some order; the non-creator must get 409 in either order because no
	// commit existed when its serialized attempt began.
	dsn := os.Getenv("NEXUS_TEST_DATABASE_URL")
	ctx := context.Background()
	gateConn, err := pgx.Connect(ctx, dsn)
	if err != nil {
		t.Fatalf("gate connect: %v", err)
	}
	t.Cleanup(func() { _ = gateConn.Close(context.Background()) })
	pollConn, err := pgx.Connect(ctx, dsn)
	if err != nil {
		t.Fatalf("poll connect: %v", err)
	}
	t.Cleanup(func() { _ = pollConn.Close(context.Background()) })

	gate, err := gateConn.Begin(ctx)
	if err != nil {
		t.Fatalf("gate begin: %v", err)
	}
	if _, err := gate.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, chat.ID); err != nil {
		t.Fatalf("gate lock: %v", err)
	}
	gateOpen := true
	defer func() {
		if gateOpen {
			_ = gate.Rollback(context.Background())
		}
	}()

	type result struct {
		role   string
		status int
		body   []byte
	}
	results := make(chan result, 2)
	start := make(chan struct{})
	var wg sync.WaitGroup
	for _, req := range []struct {
		role string
		dev  device
	}{{"creator", a1}, {"non-creator", b1}} {
		wg.Add(1)
		go func(role string, dev device) {
			defer wg.Done()
			<-start
			status, raw := rawJSONRequest(t, e, http.MethodPost,
				"/v1/chats/"+chat.ID+"/messages", dev.Token, dev.ID,
				mlsCommitBody(newClientMsgID(), role+"-initial"))
			results <- result{role: role, status: status, body: raw}
		}(req.role, req.dev)
	}
	close(start)

	// Wait until both requests are parked on the advisory lock. A parked
	// request has already run set_config and taken its REPEATABLE READ
	// snapshot, and no commit exists yet.
	deadline := time.Now().Add(20 * time.Second)
	for {
		var waiting int
		if err := pollConn.QueryRow(ctx, `
			SELECT count(*) FROM pg_stat_activity
			WHERE datname = current_database() AND pid <> pg_backend_pid()
			  AND wait_event_type = 'Lock' AND wait_event = 'advisory'`).Scan(&waiting); err != nil {
			t.Fatalf("poll advisory waiters: %v", err)
		}
		if waiting >= 2 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("only %d of 2 requests queued on the chat advisory lock", waiting)
		}
		time.Sleep(5 * time.Millisecond)
	}
	if err := gate.Commit(ctx); err != nil {
		t.Fatalf("release gate: %v", err)
	}
	gateOpen = false
	wg.Wait()
	close(results)

	byRole := map[string]result{}
	for res := range results {
		byRole[res.role] = res
	}
	creatorRes, ok := byRole["creator"]
	if !ok {
		t.Fatal("creator request produced no result")
	}
	nonCreatorRes, ok := byRole["non-creator"]
	if !ok {
		t.Fatal("non-creator request produced no result")
	}
	if creatorRes.status != http.StatusCreated {
		t.Fatalf("creator initial commit: status %d body=%s, want 201", creatorRes.status, creatorRes.body)
	}
	if nonCreatorRes.status != http.StatusConflict {
		t.Fatalf("non-creator initial commit: status %d body=%s, want 409", nonCreatorRes.status, nonCreatorRes.body)
	}
	var apiErr ErrorBody
	if err := json.Unmarshal(nonCreatorRes.body, &apiErr); err != nil {
		t.Fatalf("decode non-creator 409 body %q: %v", nonCreatorRes.body, err)
	}
	if apiErr.Code != "group_bootstrap_pending" {
		t.Fatalf("non-creator initial commit code = %q, want group_bootstrap_pending", apiErr.Code)
	}

	// Exactly the creator's commit was stored; the rejected request wrote no
	// message and queued no outbox row.
	var commits int
	var sender string
	if err := e.pool.QueryRow(ctx, `
		SELECT count(*), coalesce(min(sender_id), '') FROM messages
		WHERE chat_id = $1 AND type = 'mls_commit' AND deleted_at IS NULL`, chat.ID).
		Scan(&commits, &sender); err != nil {
		t.Fatalf("read commits: %v", err)
	}
	if commits != 1 || sender != alice.UserID {
		t.Fatalf("commits=%d sender=%s, want exactly 1 from the creator %s", commits, sender, alice.UserID)
	}
	if got := countScalar(t, e, `
		SELECT count(*) FROM device_outbox WHERE chat_id = $1`, chat.ID); got != 1 {
		t.Fatalf("outbox rows after concurrent initial commits = %d, want 1 (only the creator's commit)", got)
	}
	if got := countScalar(t, e, `
		SELECT count(*) FROM messages WHERE chat_id = $1 AND sender_id = $2`, chat.ID, bob.UserID); got != 0 {
		t.Fatalf("messages stored for the rejected non-creator request = %d, want 0", got)
	}
}

func TestGroupChatFirstCommitIsNotRestrictedToCreator(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	var group Chat
	e.do(http.MethodPost, "/v1/chats/group", a1.Token, a1.ID, map[string]any{
		"title": "Bootstrap", "member_ids": []string{bob.UserID},
	}, http.StatusCreated, &group)
	if group.CreatedBy != alice.UserID {
		t.Fatalf("group created_by = %q, want %q", group.CreatedBy, alice.UserID)
	}

	// The guard is direct-only: a group member who is not the creator may send
	// the first commit.
	first := sendEnvelope(t, e, b1, group.ID, "mls_commit", map[string]any{"commit": "AAAA", "welcome": ""})
	if first.ChatSeq != 1 {
		t.Fatalf("non-creator group first commit chat_seq = %d, want 1", first.ChatSeq)
	}
	second := sendEnvelope(t, e, a1, group.ID, "mls_commit", map[string]any{"commit": "BBBB"})
	if second.ChatSeq != 2 {
		t.Fatalf("creator group commit chat_seq = %d, want 2", second.ChatSeq)
	}
	if got := countScalar(t, e, `
		SELECT count(*) FROM messages
		WHERE chat_id = $1 AND type = 'mls_commit' AND deleted_at IS NULL`, group.ID); got != 2 {
		t.Fatalf("group commits = %d, want 2", got)
	}
}

func TestDirectChatBootstrapGuardSkipsLegacyChatWithoutCreator(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)

	// Simulate a legacy/restored direct chat that predates created_by. It has
	// no designated creator, so the guard must not reject every first commit
	// and wedge the conversation.
	if _, err := e.pool.Exec(context.Background(),
		`UPDATE chats SET created_by = NULL WHERE id = $1`, chat.ID); err != nil {
		t.Fatalf("clear created_by: %v", err)
	}
	first := sendEnvelope(t, e, b1, chat.ID, "mls_commit", map[string]any{"commit": "AAAA", "welcome": ""})
	if first.ChatSeq != 1 {
		t.Fatalf("legacy chat first commit chat_seq = %d, want 1", first.ChatSeq)
	}
	// With created_by NULL, the Chat JSON still has the key (empty string).
	if listed := chatFromList(t, e, a1, chat.ID); listed.CreatedBy != "" {
		t.Fatalf("legacy chat created_by = %q, want empty", listed.CreatedBy)
	}
}

func TestChatExposesCreatedBy(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")

	// Create (loadChat): the response a client applies must carry created_by.
	chat := e.createDirectChat(t, a1, bob.UserID)
	if chat.CreatedBy != alice.UserID {
		t.Fatalf("create response created_by = %q, want %q", chat.CreatedBy, alice.UserID)
	}

	// List (ListChats): both members see the same creator, not "me".
	if listed := chatFromList(t, e, b1, chat.ID); listed.CreatedBy != alice.UserID {
		t.Fatalf("list created_by for the non-creator = %q, want %q", listed.CreatedBy, alice.UserID)
	}
	if listed := chatFromList(t, e, a1, chat.ID); listed.CreatedBy != alice.UserID {
		t.Fatalf("list created_by for the creator = %q, want %q", listed.CreatedBy, alice.UserID)
	}

	// PATCH (loadChat): pinning must not drop the field.
	var patched Chat
	e.do(http.MethodPatch, "/v1/chats/"+chat.ID, b1.Token, b1.ID,
		map[string]any{"pinned": true}, http.StatusOK, &patched)
	if patched.CreatedBy != alice.UserID {
		t.Fatalf("PATCH created_by = %q, want %q", patched.CreatedBy, alice.UserID)
	}

	// The JSON key is always present, including for rows whose created_by is
	// NULL (the system chat), and carries the creator id for the direct chat.
	var raw []map[string]any
	e.do(http.MethodGet, "/v1/chats", b1.Token, b1.ID, nil, http.StatusOK, &raw)
	seenDirect := false
	for _, item := range raw {
		value, ok := item["created_by"]
		if !ok {
			t.Fatalf("chat %v JSON has no created_by key", item["id"])
		}
		if item["id"] == chat.ID {
			seenDirect = true
			if value != alice.UserID {
				t.Fatalf("raw JSON created_by = %v, want %q", value, alice.UserID)
			}
		}
	}
	if !seenDirect {
		t.Fatalf("direct chat %s missing from raw list", chat.ID)
	}
}

// A client that lost its MLS state (for example after a reinstall) marks the
// group-creation commit with `rekey: true`. Either participant may then start
// a fresh group; clients order resets by chat_seq so the newest one wins.
func TestDirectChatRekeyCommitFromNonCreatorAllowed(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alice")
	bob := e.register("bobby")
	a1 := e.login(alice, newULID(), "Alice iPhone")
	b1 := e.login(bob, newULID(), "Bob iPhone")
	chat := e.createDirectChat(t, a1, bob.UserID)
	if chat.CreatedBy != alice.UserID {
		t.Fatalf("created_by = %q, want %q", chat.CreatedBy, alice.UserID)
	}

	body := map[string]any{
		"client_msg_id": newClientMsgID(),
		"type":          "mls_commit",
		"payload":       map[string]any{"commit": "AAAA", "welcome": "BBBB", "rekey": true},
	}
	status, raw := rawJSONRequest(t, e, http.MethodPost, "/v1/chats/"+chat.ID+"/messages",
		b1.Token, b1.ID, body)
	if status != http.StatusCreated {
		t.Fatalf("non-creator rekey commit: status %d body=%s, want 201", status, raw)
	}
	if got := countScalar(t, e, `SELECT count(*) FROM messages WHERE chat_id = $1`, chat.ID); got != 1 {
		t.Fatalf("messages after accepted rekey = %d, want 1", got)
	}
	if got := countScalar(t, e, `SELECT count(*) FROM device_outbox WHERE chat_id = $1`, chat.ID); got != 1 {
		t.Fatalf("outbox rows after accepted rekey = %d, want 1", got)
	}
	if got := countScalar(t, e, `SELECT last_seq FROM chats WHERE id = $1`, chat.ID); got != 1 {
		t.Fatalf("chat last_seq after accepted rekey = %d, want 1", got)
	}
}
