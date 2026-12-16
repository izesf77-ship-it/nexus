package mvp

// MLS commit serialization.
//
// MLS members can only apply one commit per epoch. Two clients committing "at
// the same time" in one chat therefore produce a race the server must not turn
// into interleaved chat_seq numbers: chat B bumps the chat seq and fans out
// event A before B, but the commits were generated against the same base epoch,
// and whichever device applies the second one sees a stale epoch.
//
// The server never sees the plaintext or the MLS epoch: the payload is opaque
// ciphertext. What it *can* do is give commits a single global order per chat.
// Every mls_commit send goes through one short PostgreSQL transaction that takes
// pg_advisory_xact_lock(hashtextextended(chat_id, 0)) before calling the normal
// delivery engine. The lock is keyed by the chat id, so unrelated chats never
// block each other, and it is held by the database, so it also serializes across
// multiple API processes sharing one PostgreSQL.
//
// What this does NOT do:
//   - It cannot verify a commit's epoch, reject a commit generated against an
//     old epoch, or repair a group whose members already diverged. That remains
//     the MLS client's job (process the commit, detect a stale epoch, rejoin or
//     recover); claiming server-side stale-commit detection here would be a lie.
//   - It does not change the wire format or E2EE: the commit is still stored and
//     fanned out byte-for-byte as the client sent it.
//
// What it does guarantee:
//   - concurrent commits for one chat are applied one at a time, in the order
//     the advisory lock granted;
//   - if a commit waits longer than mlsCommitLockTimeout, the sender gets a
//     clean 409 (mls_commit_conflict), not a half-applied commit; retrying with
//     the same client_msg_id is idempotent;
//   - the normal client_msg_id dedupe path is untouched, because the inner send
//     is the same delivery engine used by every other envelope type.
//
// Direct-chat bootstrap guard:
//
// A direct chat is materialized lazily, so both sides can race to create the
// MLS group. If the non-creator sends its own epoch-1 commit (with its own
// Welcome) before it has processed the creator's Welcome, the two devices end
// up in two independent groups and nothing decrypts. To keep that from
// happening, the first non-deleted mls_commit in a direct chat may only be sent
// by the chat's created_by. Everybody else gets 409 group_bootstrap_pending
// until that commit exists, at which point any member may commit again (roster
// changes). Group chats are deliberately not restricted: their bootstrap flow
// is different and the creator is not the only side that may commit first.
//
// The reset protocol supersedes this for current clients: a group-creation
// commit carries `"rekey": true` and may be sent by either participant. Such
// resets are ordered by the same per-chat serialization and identified by
// chat_seq, so the newest reset wins in both clients. Old clients never send
// the marker and remain subject to the creator-only guard.
//
// The guard runs inside the same serialized transaction as the advisory lock,
// before the delivery send, so a rejected bootstrap stores nothing and queues
// no outbox event. Two concurrent initial commits therefore produce exactly
// one accepted commit (the creator's) and one 409. Membership and the normal
// message rate limit run before this path, so a rejected bootstrap is not a
// free request: it still spends its msg:min slot, like the other commit 409
// (mls_commit_conflict) does. That is intentional and unchanged.
//
// A direct chat always gets created_by from CreateDirectChat. A legacy or
// restored direct chat with NULL/empty created_by has no creator to designate,
// so the guard is skipped for it instead of wedging every first commit.

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// mlsCommitLockTimeout bounds how long one commit waits for another commit in
// the same chat. The value is a variable so tests can shorten it.
var mlsCommitLockTimeout = 5 * time.Second

// errMLSCommitConflict means the commit could not get its turn in time. It is
// not a stale-epoch verdict: the commit was never applied, and a retry with the
// same client_msg_id will be safe.
var errMLSCommitConflict = errors.New("mls commit conflict")

// errGroupBootstrapPending means the sender may not create a direct chat's MLS
// group yet: the creator's first commit has not been accepted. Nothing was
// stored for this request.
var errGroupBootstrapPending = errors.New("group bootstrap pending")

// mlsCommitSlots bounds how many serialized commit sends may be in flight on
// this process at once. Each send holds one pooled connection for the advisory
// lock transaction and needs a second connection for the delivery send; without
// a bound, enough concurrent commits could occupy the whole pool while waiting
// for a lock, and the lock holder would never get a connection to finish. The
// slot count is derived from the pool size so this path can never starve itself.
func mlsCommitSlotsFor(poolMaxConns int32) int {
	slots := int(poolMaxConns) / 3
	if slots < 1 {
		slots = 1
	}
	if slots > 8 {
		slots = 8
	}
	return slots
}

// sendMLSCommitSerialized is the dedicated serialized path for mls_commit. It
// opens a transaction whose only purpose is the advisory lock, calls the normal
// idempotent delivery send, and commits. The transaction contains no writes of
// its own, so a failure here can never leave a message partially stored: the
// inner send is atomic by itself.
func (s *Server) sendMLSCommitSerialized(ctx context.Context, claims delivery.Claims, chatID string, req delivery.SendRequest) (delivery.SendResult, error) {
	select {
	case s.mlsCommitSlots <- struct{}{}:
		defer func() { <-s.mlsCommitSlots }()
	case <-ctx.Done():
		return delivery.SendResult{}, ctx.Err()
	}

	// REPEATABLE READ freezes the transaction's snapshot at its first statement,
	// before the lock wait. The guard must answer "did a commit exist when this
	// serialized attempt began?", not "does one exist now that the lock is
	// mine?". Under READ COMMITTED, a non-creator whose request started before
	// the creator's commit could be let through if the creator won the lock
	// first: it would see the fresh commit and create a second initial commit.
	// With the snapshot, such a concurrent attempt stays an initial one and is
	// rejected; a request that starts after the creator's commit is committed
	// sees it and is allowed. This transaction only reads, so the isolation
	// level cannot affect the message write: delivery.Send still writes the
	// message and its outbox rows atomically in its own transaction.
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead})
	if err != nil {
		return delivery.SendResult{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// SET LOCAL statement_timeout (set_config with is_local=true) only affects
	// this transaction. A commit that cannot get the lock in time fails the
	// lock statement itself, which is why the transaction contains nothing else
	// that could be half-done.
	timeoutMS := strconv.FormatInt(mlsCommitLockTimeout.Milliseconds(), 10) + "ms"
	if _, err := tx.Exec(ctx, `SELECT set_config('statement_timeout', $1, true)`, timeoutMS); err != nil {
		return delivery.SendResult{}, err
	}
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, chatID); err != nil {
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) && pgErr.Code == "57014" {
			return delivery.SendResult{}, errMLSCommitConflict
		}
		return delivery.SendResult{}, err
	}

	// The lock is held across the whole send. This is what turns "two commits
	// race for the same epoch" into a defined order.
	if err := directBootstrapGuard(ctx, tx, chatID, claims.UserID, req.Payload); err != nil {
		return delivery.SendResult{}, err
	}
	res, err := s.delivery.Send(ctx, claims, chatID, req)
	if err != nil {
		return delivery.SendResult{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		// The message is already committed by the inner send. The client gets
		// an error and retries with the same client_msg_id, which the engine
		// resolves as a duplicate instead of writing a second commit.
		slog.Error("mls commit lock commit failed after send", "chat_id", chatID, "err", err)
		return delivery.SendResult{}, err
	}
	return res, nil
}

// directBootstrapGuard allows the first non-deleted mls_commit of a legacy
// direct chat only from the chat's creator. A commit that explicitly marks
// itself as a group (re)creation (`rekey: true`) is allowed from either
// participant: current clients resolve such concurrent resets by chat_seq.
// It is called with the per-chat advisory lock held and before the delivery
// send, so rejecting here stores no message and queues no outbox event. The
// guard is intentionally no-op for every other chat type, including groups.
// After the first commit exists, either participant may commit again (roster
// changes); the check does not care who sent it.
func directBootstrapGuard(ctx context.Context, tx pgx.Tx, chatID, userID string, payload []byte) error {
	var chatType, createdBy string
	var hasCommit bool
	err := tx.QueryRow(ctx, `
		SELECT c.type, coalesce(c.created_by, ''),
		       EXISTS (
		           SELECT 1 FROM messages m
		           WHERE m.chat_id = c.id AND m.type = 'mls_commit' AND m.deleted_at IS NULL
		       )
		FROM chats c
		WHERE c.id = $1 AND c.deleted_at IS NULL`, chatID).
		Scan(&chatType, &createdBy, &hasCommit)
	if errors.Is(err, pgx.ErrNoRows) {
		// The delivery send reports a deleted or missing chat exactly as it
		// did before; this guard only decides whether a bootstrap is allowed.
		return nil
	}
	if err != nil {
		return err
	}
	// A new client marks an intentional group (re)creation with `rekey: true`.
	// Either participant may then start a fresh MLS group (for example after a
	// reinstalled app lost its private keys). Clients order such resets by the
	// server-assigned chat_seq: the newest reset wins, so this cannot recreate
	// the permanent fork the creator-only rule was protecting against. Old
	// clients do not send the marker and remain subject to the guard.
	var marker struct {
		Rekey bool `json:"rekey"`
	}
	_ = json.Unmarshal(payload, &marker)
	// Empty created_by means legacy/restored data with no designated creator;
	// letting either participant bootstrap is safer than making the chat
	// impossible to start. New direct chats always have created_by set.
	if chatType != "direct" || hasCommit || createdBy == "" || createdBy == userID || marker.Rekey {
		return nil
	}
	return errGroupBootstrapPending
}
