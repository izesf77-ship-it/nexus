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

import (
	"context"
	"errors"
	"log/slog"
	"strconv"
	"time"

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

	tx, err := s.pool.Begin(ctx)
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
