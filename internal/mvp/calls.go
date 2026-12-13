package mvp

// Call signalling and 1:1 call history.
//
// The backend never sees media. A call is a row in `calls` plus a small
// participant state machine; audio and video travel directly between the app
// and the LiveKit SFU (call_tokens.go issues the short-lived join credentials).
// What this file owns:
//
//   - authorization: only members of a DIRECT chat may call each other, blocks
//     are honoured in both directions, and blocked/limited accounts cannot call;
//   - an atomic busy guarantee: the partial unique index
//     call_participants_live_user_uniq ensures an account is in at most one
//     live (ringing or joined) call even under concurrent requests;
//   - idempotent creation keyed by (initiator_id, client_call_id): a network
//     retry returns the same call and never rings the other side twice;
//   - a strict state machine: ringing -> active -> ended, and
//     ringing -> declined | missed | busy | ended(canceled). Every transition
//     is a conditional UPDATE inside one transaction, so two racing requests
//     cannot both win (the loser sees 409 and an honest current state);
//   - delivery of call.invite / call.accept / call.reject / call.cancel /
//     call.end through the EXISTING sequenced outbox socket (/v1/ws). Events
//     are queued in the same transaction as the state change, so a client can
//     never be told about a transition that did not happen, or miss one that
//     did (it replays after reconnecting like any other event);
//   - a ringing timeout (30s by default) that turns an unanswered call into
//     'missed' and emits call.end, even if neither side sends anything.
//
// Calls are 1:1 and direct-chat only for the alpha: a group call needs a
// partial-accept model and more SFU capacity than a 2 vCPU VPS can carry. The
// schema (call_participants) is already N-participant shaped so group calls do
// not need a migration later.
//
// No media is stored, proxied, recorded or egressed anywhere.

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

const (
	callKindAudio = "audio"
	callKindVideo = "video"

	callStatusRinging  = "ringing"
	callStatusActive   = "active"
	callStatusEnded    = "ended"
	callStatusMissed   = "missed"
	callStatusDeclined = "declined"
	callStatusBusy     = "busy"
	callStatusFailed   = "failed"

	callEventInvite = "call.invite"
	callEventAccept = "call.accept"
	callEventReject = "call.reject"
	callEventCancel = "call.cancel"
	callEventEnd    = "call.end"

	callEndReasonHangup   = "hangup"
	callEndReasonCanceled = "canceled"
	callEndReasonDeclined = "declined"
	callEndReasonTimeout  = "timeout"
	callEndReasonBusy     = "busy"

	// defaultCallRingingTimeout is the product promise: 30 seconds of ringing,
	// then the call is missed. It is a field on Server so tests can compress it
	// instead of sleeping for half a minute.
	defaultCallRingingTimeout = 30 * time.Second
	callTimeoutSweepInterval  = 2 * time.Second
	callTimeoutSweepBatch     = 50

	callHistoryDefaultLimit = 50
	callHistoryMaxLimit     = 100
	maxClientCallIDLength   = 128
)

var (
	errCallNotMember  = errors.New("not a member of this chat")
	errCallSystemChat = errors.New("the system chat cannot be called")
	errCallNotDirect  = errors.New("calls are 1:1 only")
	errCallNoPeer     = errors.New("chat has no other member")
)

// Call is the wire representation of one call. Media keys never appear here.
type Call struct {
	ID          string `json:"call_id"`
	ChatID      string `json:"chat_id"`
	InitiatorID string `json:"initiator_id"`
	Kind        string `json:"kind"`
	Status      string `json:"status"`
	StartedAt   string `json:"started_at"`
	AnsweredAt  string `json:"answered_at,omitempty"`
	EndedAt     string `json:"ended_at,omitempty"`
	EndReason   string `json:"end_reason,omitempty"`
	// RingExpiresAt is when an unanswered call becomes missed. Set only while
	// status is ringing, so the callee can draw an honest countdown.
	RingExpiresAt string `json:"ring_expires_at,omitempty"`
	// Peer is the other person in a direct call, relative to the caller of the
	// API. It saves the client a second request when it shows the call screen
	// or a history row.
	Peer *User `json:"peer,omitempty"`
	// LiveKit carries the join credentials for the device that made the
	// request. It is present on create, on accept and on GET while the call is
	// live. The API secret is never part of it.
	LiveKit *liveKitSession `json:"livekit,omitempty"`
}

// createCallResponse is the create endpoint's body: the call plus whether this
// request was a replay. Embedding keeps the call fields flat on the wire so a
// client can decode the same APICall shape everywhere.
type createCallResponse struct {
	Call
	Duplicate bool `json:"duplicate"`
}

// callSelectColumns is shared by every single-call load so the scan order
// cannot drift between handlers.
const callSelectColumns = `id, chat_id, initiator_id, kind, status, started_at, answered_at, ended_at, coalesce(end_reason, '')`

func formatCallTime(t time.Time) string { return t.UTC().Format(time.RFC3339) }

// callRowScanner is satisfied by pgx.Row and lets one scan implementation serve
// pool queries and transaction queries alike.
func (s *Server) scanCallTimes(row pgx.Row) (Call, time.Time, error) {
	var (
		c        Call
		started  time.Time
		answered *time.Time
		ended    *time.Time
	)
	if err := row.Scan(&c.ID, &c.ChatID, &c.InitiatorID, &c.Kind, &c.Status,
		&started, &answered, &ended, &c.EndReason); err != nil {
		return Call{}, time.Time{}, err
	}
	c.StartedAt = formatCallTime(started)
	if answered != nil {
		c.AnsweredAt = formatCallTime(*answered)
	}
	if ended != nil {
		c.EndedAt = formatCallTime(*ended)
	}
	if c.Status == callStatusRinging {
		c.RingExpiresAt = formatCallTime(started.Add(s.callRingTimeout))
	}
	return c, started, nil
}

func (s *Server) scanCall(row pgx.Row) (Call, error) {
	c, _, err := s.scanCallTimes(row)
	return c, err
}

// callQuerier is the read interface both *pgxpool.Pool and pgx.Tx satisfy.
type callQuerier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}

// callPeer returns the other member of the chat as a User, or nil when the
// roster changed under us. It is relative to viewerID on purpose: for the
// callee the peer is the caller.
func (s *Server) callPeer(ctx context.Context, q callQuerier, chatID, viewerID string) *User {
	var (
		u      User
		avatar *string
	)
	err := q.QueryRow(ctx, `
		SELECT u.id, coalesce(u.username, ''), u.display_name, coalesce(u.bio, ''),
		       u.verified, u.is_system, u.avatar_media_id
		FROM chat_members cm JOIN users u ON u.id = cm.user_id
		WHERE cm.chat_id = $1 AND cm.user_id <> $2 AND cm.left_at IS NULL
		ORDER BY cm.user_id LIMIT 1`, chatID, viewerID).
		Scan(&u.ID, &u.Username, &u.DisplayName, &u.Bio, &u.Verified, &u.Official, &avatar)
	if err != nil {
		return nil
	}
	u.AvatarURL = avatarPath(avatar)
	return &u
}

// callChatPeer validates that userID may start a call in chatID and returns the
// account on the other end. The membership query is the same shape the message
// endpoints use, so a chat a caller cannot see is a 403, not a leak.
func (s *Server) callChatPeer(ctx context.Context, chatID, userID string) (string, error) {
	var chatType string
	err := s.pool.QueryRow(ctx, `
		SELECT c.type FROM chats c
		JOIN chat_members cm ON cm.chat_id = c.id AND cm.user_id = $2 AND cm.left_at IS NULL
		WHERE c.id = $1 AND c.deleted_at IS NULL`, chatID, userID).Scan(&chatType)
	if isNoRows(err) {
		return "", errCallNotMember
	}
	if err != nil {
		return "", err
	}
	if chatType == "system" {
		return "", errCallSystemChat
	}
	if chatType != "direct" {
		return "", errCallNotDirect
	}
	var peerID string
	err = s.pool.QueryRow(ctx, `
		SELECT user_id FROM chat_members
		WHERE chat_id = $1 AND user_id <> $2 AND left_at IS NULL
		ORDER BY user_id LIMIT 1`, chatID, userID).Scan(&peerID)
	if isNoRows(err) {
		return "", errCallNoPeer
	}
	return peerID, err
}

func writeLiveKitUnavailable(w http.ResponseWriter) {
	writeError(w, http.StatusServiceUnavailable, "livekit_unavailable",
		"calling is not configured on this server")
}

// decodeOptionalJSON accepts an absent body (the control endpoints take no
// parameters) without turning an empty request into a decode error.
func decodeOptionalJSON(r *http.Request, dst any) error {
	if r.Body == nil || r.ContentLength == 0 {
		return nil
	}
	err := decodeJSON(r, dst)
	if errors.Is(err, io.EOF) {
		return nil
	}
	return err
}

// --- create ----------------------------------------------------------------

// CreateCall starts a 1:1 call in a direct chat.
//
//	POST /v1/chats/{id}/calls {"kind":"audio"|"video","client_call_id":"..."}
func (s *Server) CreateCall(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID := r.PathValue("id")
	if !isULID(chatID) {
		writeError(w, http.StatusNotFound, "not_found", "chat not found")
		return
	}
	var req struct {
		Kind         string `json:"kind"`
		ClientCallID string `json:"client_call_id"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	kind := strings.ToLower(strings.TrimSpace(req.Kind))
	if kind != callKindAudio && kind != callKindVideo {
		writeError(w, http.StatusBadRequest, "invalid_kind", "kind must be audio or video")
		return
	}
	clientCallID := strings.TrimSpace(req.ClientCallID)
	if clientCallID == "" || len(clientCallID) > maxClientCallIDLength {
		writeError(w, http.StatusBadRequest, "invalid_client_call_id",
			"client_call_id is required (max 128 characters)")
		return
	}
	ctx := r.Context()

	// A ringing call that nobody answered must not keep anybody "busy" after a
	// server restart or a crashed sweeper, so every call request first expires
	// what is already stale.
	if err := s.expireStaleCalls(ctx); err != nil {
		slog.Warn("call timeout sweep failed", "err", err.Error())
	}

	peerID, err := s.callChatPeer(ctx, chatID, c.UserID)
	switch {
	case errors.Is(err, errCallNotMember):
		writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
		return
	case errors.Is(err, errCallSystemChat):
		writeError(w, http.StatusForbidden, "system_chat", "the NEXUS chat cannot be called")
		return
	case errors.Is(err, errCallNotDirect):
		writeError(w, http.StatusConflict, "calls_not_supported",
			"calls are available in direct chats only")
		return
	case errors.Is(err, errCallNoPeer):
		writeError(w, http.StatusConflict, "calls_not_supported", "the chat has no other member")
		return
	case err != nil:
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	blocked, err := s.isBlockedEither(ctx, c.UserID, peerID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if blocked {
		writeError(w, http.StatusForbidden, "blocked", "calling is not allowed")
		return
	}
	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	if st.Level == trust.LevelBlocked {
		writeError(w, http.StatusForbidden, "account_blocked", "this account cannot start calls")
		return
	}

	// Config first: without it a created call could never be joined, and the
	// task is explicit that no fake token may be issued.
	cfg, ok := liveKitFromEnv()
	if !ok {
		writeLiveKitUnavailable(w)
		return
	}

	// Idempotent replay comes BEFORE the busy check: a retry of a create that
	// succeeded now sees the caller as "already in a call" (this very call), so
	// busy must not turn a replay into a 409.
	if existing, lookupErr := s.loadCallByClientID(ctx, c.UserID, clientCallID); lookupErr == nil {
		s.respondCreateReplay(w, r, c, existing, chatID, kind, cfg)
		return
	} else if !isNoRows(lookupErr) {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	// Fast, friendly busy report for the caller. The authoritative check is the
	// partial unique index inside the transaction below.
	var callerLive bool
	if err := s.pool.QueryRow(ctx, `
		SELECT EXISTS(SELECT 1 FROM call_participants
		              WHERE user_id = $1 AND state IN ('invited', 'joined'))`,
		c.UserID).Scan(&callerLive); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if callerLive {
		writeError(w, http.StatusConflict, "busy", "you are already on a call")
		return
	}

	peer := s.callPeer(ctx, s.pool, chatID, c.UserID)

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	callID := newULID()
	var startedAt time.Time
	err = tx.QueryRow(ctx, `
		INSERT INTO calls (id, chat_id, initiator_id, kind, status, client_call_id)
		VALUES ($1, $2, $3, $4, 'ringing', $5)
		RETURNING started_at`, callID, chatID, c.UserID, kind, clientCallID).Scan(&startedAt)
	if err != nil {
		if isUnique(err) {
			// A concurrent duplicate create won the race. Roll back and answer
			// with the call that exists instead of a second invite.
			_ = tx.Rollback(ctx)
			winner, lookupErr := s.loadCallByClientID(ctx, c.UserID, clientCallID)
			if lookupErr != nil {
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			}
			s.respondCreateReplay(w, r, c, winner, chatID, kind, cfg)
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	// The caller joins immediately; the callee is only invited (every device of
	// the account rings). A unique violation here means somebody in the call is
	// already live in another one: that is the atomic busy check.
	if _, err := tx.Exec(ctx, `
		INSERT INTO call_participants (call_id, user_id, device_id, state, joined_at)
		VALUES ($1, $2, $3, 'joined', now())`, callID, c.UserID, c.DeviceID); err != nil {
		if isUnique(err) {
			_ = tx.Rollback(ctx)
			s.recordBusyCall(ctx, chatID, c.UserID, kind, clientCallID)
			writeError(w, http.StatusConflict, "busy", "you are already on a call")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO call_participants (call_id, user_id, state)
		VALUES ($1, $2, 'invited')`, callID, peerID); err != nil {
		if isUnique(err) {
			_ = tx.Rollback(ctx)
			s.recordBusyCall(ctx, chatID, c.UserID, kind, clientCallID)
			writeError(w, http.StatusConflict, "busy", "the other person is on another call")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	call := Call{
		ID:          callID,
		ChatID:      chatID,
		InitiatorID: c.UserID,
		Kind:        kind,
		Status:      callStatusRinging,
		StartedAt:   formatCallTime(startedAt),
		Peer:        peer,
	}
	call.RingExpiresAt = formatCallTime(startedAt.Add(s.callRingTimeout))
	if err := s.fanOutCallEvent(ctx, tx, chatID, c.DeviceID, callEventInvite, call, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	lk, err := newCallLiveKit(cfg, callID, c.DeviceID, time.Now())
	if err != nil {
		writeLiveKitUnavailable(w)
		return
	}
	call.LiveKit = &lk
	s.notifyCallPush(chatID, callID, []string{peerID})
	writeJSON(w, http.StatusCreated, createCallResponse{Call: call, Duplicate: false})
}

// respondCreateReplay answers a create request whose call already exists. The
// replay must not fan out another call.invite and must not create a second row.
func (s *Server) respondCreateReplay(w http.ResponseWriter, r *http.Request, c session.Claims,
	existing Call, chatID, kind string, cfg liveKitConfig) {
	if existing.ChatID != chatID || existing.Kind != kind {
		writeError(w, http.StatusConflict, "idempotency_conflict",
			"client_call_id was already used for a different call")
		return
	}
	// A call that was rejected as busy is a rejected request even on replay.
	if existing.Status == callStatusBusy {
		writeError(w, http.StatusConflict, "busy", "the other person is on another call")
		return
	}
	if existing.Status == callStatusRinging || existing.Status == callStatusActive {
		if lk, err := newCallLiveKit(cfg, existing.ID, c.DeviceID, time.Now()); err == nil {
			existing.LiveKit = &lk
		}
	}
	existing.Peer = s.callPeer(r.Context(), s.pool, existing.ChatID, c.UserID)
	writeJSON(w, http.StatusOK, createCallResponse{Call: existing, Duplicate: true})
}

func (s *Server) loadCallByClientID(ctx context.Context, initiatorID, clientCallID string) (Call, error) {
	return s.scanCall(s.pool.QueryRow(ctx, `
		SELECT `+callSelectColumns+` FROM calls
		WHERE initiator_id = $1 AND client_call_id = $2`, initiatorID, clientCallID))
}

// recordBusyCall writes a terminal 'busy' history row for a call that could not
// ring because somebody was already in one. It deliberately has no participant
// rows (nobody was ever part of it), so the live-call unique index is untouched.
func (s *Server) recordBusyCall(ctx context.Context, chatID, initiatorID, kind, clientCallID string) {
	_, err := s.pool.Exec(ctx, `
		INSERT INTO calls (id, chat_id, initiator_id, kind, status, client_call_id,
		                   started_at, ended_at, end_reason)
		VALUES ($1, $2, $3, $4, 'busy', $5, now(), now(), 'busy')
		ON CONFLICT (initiator_id, client_call_id) DO NOTHING`,
		newULID(), chatID, initiatorID, kind, clientCallID)
	if err != nil {
		slog.Warn("could not record busy call", "err", err.Error())
	}
}

// --- transitions -----------------------------------------------------------

// loadCallForUpdate locks one call row for the duration of a state transition.
func (s *Server) loadCallForUpdate(ctx context.Context, tx pgx.Tx, callID string) (Call, time.Time, error) {
	return s.scanCallTimes(tx.QueryRow(ctx, `
		SELECT `+callSelectColumns+` FROM calls WHERE id = $1 FOR UPDATE`, callID))
}

func (s *Server) participantState(ctx context.Context, q callQuerier, callID, userID string) (string, error) {
	var state string
	err := q.QueryRow(ctx, `
		SELECT state FROM call_participants WHERE call_id = $1 AND user_id = $2`,
		callID, userID).Scan(&state)
	return state, err
}

// fanOutCallEvent queues one call event for every live-capable device of the
// chat except exceptDevice. It runs inside the transition's transaction: the
// state change and the notification are committed together.
//
// The durable payload is computed per RECIPIENT USER, never once for the whole
// fan-out: Call.Peer is viewer-relative (see callPeer), so the callee must see
// the caller while the caller's account must see the callee. Marshalling a
// single Call built with the actor's peer for every device is what made the
// callee ring showing its own profile. Every device of one account still gets
// byte-identical JSON, so the phone and the tablet cannot disagree; only the
// account boundary changes the payload.
func (s *Server) fanOutCallEvent(ctx context.Context, tx pgx.Tx, chatID, exceptDevice, eventType string, call Call, actorID string) error {
	type recipient struct {
		userID    string
		deviceIDs []string
	}

	rows, err := tx.Query(ctx, `
		SELECT d.id, d.user_id FROM devices d
		JOIN chat_members cm ON cm.user_id = d.user_id AND cm.chat_id = $1 AND cm.left_at IS NULL
		WHERE d.revoked_at IS NULL AND d.id <> $2
		ORDER BY d.user_id, d.id`, chatID, exceptDevice)
	if err != nil {
		return err
	}
	var recipients []recipient
	byUser := map[string]int{}
	for rows.Next() {
		var deviceID, userID string
		if err := rows.Scan(&deviceID, &userID); err != nil {
			rows.Close()
			return err
		}
		idx, ok := byUser[userID]
		if !ok {
			idx = len(recipients)
			byUser[userID] = idx
			recipients = append(recipients, recipient{userID: userID})
		}
		recipients[idx].deviceIDs = append(recipients[idx].deviceIDs, deviceID)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}

	store := s.delivery.Store()
	for _, r := range recipients {
		view := call
		// One peer lookup per account, not per device. nil only when the roster
		// changed under the transaction; Marshal then omits the field.
		view.Peer = s.callPeer(ctx, tx, chatID, r.userID)
		raw, err := json.Marshal(struct {
			Call
			// State is an alias of Status kept because it reads naturally for
			// a signalling event; both always carry the same value.
			State   string `json:"state"`
			ActorID string `json:"actor_id"`
		}{Call: view, State: view.Status, ActorID: actorID})
		if err != nil {
			return err
		}
		for _, deviceID := range r.deviceIDs {
			seq, err := store.BumpDeviceSeq(ctx, tx, deviceID)
			if err != nil {
				return err
			}
			if err := store.InsertOutbox(ctx, tx, deviceID, seq, delivery.NewULID(),
				eventType, chatID, 0, raw); err != nil {
				return err
			}
		}
	}
	return nil
}

// AcceptCall answers an incoming call. Only the invited callee may accept it.
//
//	POST /v1/calls/{id}/accept
func (s *Server) AcceptCall(w http.ResponseWriter, r *http.Request, c session.Claims) {
	callID := r.PathValue("id")
	if !isULID(callID) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	ctx := r.Context()
	if _, err := s.expireRingingCall(ctx, callID); err != nil {
		slog.Warn("call timeout sweep failed", "err", err.Error())
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	call, _, err := s.loadCallForUpdate(ctx, tx, callID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	state, err := s.participantState(ctx, tx, callID, c.UserID)
	if isNoRows(err) {
		// Not a participant: do not confirm that the call exists.
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	// Idempotent accept: a retry after a lost response must not fail. Only the
	// callee can be in this state; the initiator was joined from the start.
	if call.Status == callStatusActive && state == "joined" && call.InitiatorID != c.UserID {
		s.respondCall(w, r, c, call)
		return
	}
	if call.InitiatorID == c.UserID {
		writeError(w, http.StatusForbidden, "forbidden", "only the callee can accept this call")
		return
	}
	// A call that is no longer ringing is a state error, not an authorization
	// error: the callee must see "call_not_ringing" even after rejecting or
	// missing it.
	if call.Status != callStatusRinging {
		writeError(w, http.StatusConflict, "call_not_ringing", "this call is no longer ringing")
		return
	}
	if state != "invited" {
		writeError(w, http.StatusForbidden, "forbidden", "only the callee can accept this call")
		return
	}
	cfg, ok := liveKitFromEnv()
	if !ok {
		writeLiveKitUnavailable(w)
		return
	}
	// Mint before commit: if the configuration is broken, the call must not
	// become active without credentials the accepter can use.
	lk, err := newCallLiveKit(cfg, callID, c.DeviceID, time.Now())
	if err != nil {
		writeLiveKitUnavailable(w)
		return
	}
	tag, err := tx.Exec(ctx, `
		UPDATE calls SET status = 'active', answered_at = now()
		WHERE id = $1 AND status = 'ringing'`, callID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 0 {
		writeError(w, http.StatusConflict, "call_not_ringing", "this call is no longer ringing")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE call_participants
		SET state = 'joined', device_id = $3, joined_at = now(), updated_at = now()
		WHERE call_id = $1 AND user_id = $2`, callID, c.UserID, c.DeviceID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	call.Status = callStatusActive
	call.AnsweredAt = formatCallTime(time.Now())
	call.RingExpiresAt = ""
	call.Peer = s.callPeer(ctx, tx, call.ChatID, c.UserID)
	if err := s.fanOutCallEvent(ctx, tx, call.ChatID, c.DeviceID, callEventAccept, call, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	call.LiveKit = &lk
	writeJSON(w, http.StatusOK, call)
}

// respondCall returns the current call and, when it is still live, a fresh
// LiveKit token for the requesting device.
func (s *Server) respondCall(w http.ResponseWriter, r *http.Request, c session.Claims, call Call) {
	if call.Status == callStatusRinging || call.Status == callStatusActive {
		if cfg, ok := liveKitFromEnv(); ok {
			if lk, err := newCallLiveKit(cfg, call.ID, c.DeviceID, time.Now()); err == nil {
				call.LiveKit = &lk
			}
		}
	}
	call.Peer = s.callPeer(r.Context(), s.pool, call.ChatID, c.UserID)
	writeJSON(w, http.StatusOK, call)
}

// RejectCall declines an incoming ringing call. Only the callee may reject.
//
//	POST /v1/calls/{id}/reject {"reason":"declined"}   (body optional)
func (s *Server) RejectCall(w http.ResponseWriter, r *http.Request, c session.Claims) {
	callID := r.PathValue("id")
	if !isULID(callID) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	var req struct {
		Reason string `json:"reason"`
	}
	if err := decodeOptionalJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	reason := strings.TrimSpace(req.Reason)
	if reason != "" && reason != callEndReasonDeclined {
		writeError(w, http.StatusBadRequest, "invalid_reason", "reason must be declined")
		return
	}
	ctx := r.Context()
	if _, err := s.expireRingingCall(ctx, callID); err != nil {
		slog.Warn("call timeout sweep failed", "err", err.Error())
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	call, _, err := s.loadCallForUpdate(ctx, tx, callID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	state, err := s.participantState(ctx, tx, callID, c.UserID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if call.InitiatorID == c.UserID {
		writeError(w, http.StatusForbidden, "forbidden", "only the callee can reject this call")
		return
	}
	// Idempotent reject.
	if call.Status == callStatusDeclined && state == "declined" {
		s.respondCall(w, r, c, call)
		return
	}
	if call.Status != callStatusRinging || state != "invited" {
		writeError(w, http.StatusConflict, "call_not_ringing", "this call is no longer ringing")
		return
	}
	endedAt := time.Now()
	tag, err := tx.Exec(ctx, `
		UPDATE calls SET status = 'declined', ended_at = now(), end_reason = 'declined'
		WHERE id = $1 AND status = 'ringing'`, callID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 0 {
		writeError(w, http.StatusConflict, "call_not_ringing", "this call is no longer ringing")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE call_participants
		SET state = CASE WHEN user_id = $2 THEN 'declined' ELSE 'left' END,
		    left_at = coalesce(left_at, now()), updated_at = now()
		WHERE call_id = $1 AND state IN ('invited', 'joined')`, callID, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	call.Status = callStatusDeclined
	call.EndedAt = formatCallTime(endedAt)
	call.EndReason = callEndReasonDeclined
	call.RingExpiresAt = ""
	call.Peer = s.callPeer(ctx, tx, call.ChatID, c.UserID)
	if err := s.fanOutCallEvent(ctx, tx, call.ChatID, c.DeviceID, callEventReject, call, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, call)
}

// CancelCall withdraws a still-ringing call. Only the initiator may cancel.
//
//	POST /v1/calls/{id}/cancel
func (s *Server) CancelCall(w http.ResponseWriter, r *http.Request, c session.Claims) {
	callID := r.PathValue("id")
	if !isULID(callID) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err := decodeOptionalJSON(r, &struct{}{}); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ctx := r.Context()
	if _, err := s.expireRingingCall(ctx, callID); err != nil {
		slog.Warn("call timeout sweep failed", "err", err.Error())
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	call, _, err := s.loadCallForUpdate(ctx, tx, callID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if call.InitiatorID != c.UserID {
		writeError(w, http.StatusForbidden, "forbidden", "only the caller can cancel this call")
		return
	}
	// Idempotent cancel.
	if call.Status == callStatusEnded && call.EndReason == callEndReasonCanceled {
		s.respondCall(w, r, c, call)
		return
	}
	if call.Status == callStatusActive {
		writeError(w, http.StatusConflict, "call_active", "the call was answered; use end")
		return
	}
	if call.Status != callStatusRinging {
		writeError(w, http.StatusConflict, "call_not_ringing", "this call is no longer ringing")
		return
	}
	endedAt := time.Now()
	tag, err := tx.Exec(ctx, `
		UPDATE calls SET status = 'ended', ended_at = now(), end_reason = 'canceled'
		WHERE id = $1 AND status = 'ringing'`, callID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 0 {
		writeError(w, http.StatusConflict, "call_not_ringing", "this call is no longer ringing")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE call_participants
		SET state = 'left', left_at = coalesce(left_at, now()), updated_at = now()
		WHERE call_id = $1 AND state IN ('invited', 'joined')`, callID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	call.Status = callStatusEnded
	call.EndedAt = formatCallTime(endedAt)
	call.EndReason = callEndReasonCanceled
	call.RingExpiresAt = ""
	call.Peer = s.callPeer(ctx, tx, call.ChatID, c.UserID)
	if err := s.fanOutCallEvent(ctx, tx, call.ChatID, c.DeviceID, callEventCancel, call, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, call)
}

// EndCall hangs up an active call. Either participant may end it.
//
//	POST /v1/calls/{id}/end
func (s *Server) EndCall(w http.ResponseWriter, r *http.Request, c session.Claims) {
	callID := r.PathValue("id")
	if !isULID(callID) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err := decodeOptionalJSON(r, &struct{}{}); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	ctx := r.Context()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	call, _, err := s.loadCallForUpdate(ctx, tx, callID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := s.participantState(ctx, tx, callID, c.UserID); isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	} else if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	// Idempotent end: a duplicated hang-up is a no-op, not an error.
	if call.Status != callStatusRinging && call.Status != callStatusActive {
		s.respondCall(w, r, c, call)
		return
	}
	if call.Status != callStatusActive {
		writeError(w, http.StatusConflict, "call_not_ringing",
			"the call is still ringing; cancel or reject it instead")
		return
	}
	endedAt := time.Now()
	tag, err := tx.Exec(ctx, `
		UPDATE calls SET status = 'ended', ended_at = now(), end_reason = 'hangup'
		WHERE id = $1 AND status = 'active'`, callID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 0 {
		writeError(w, http.StatusConflict, "call_not_ringing", "the call is no longer active")
		return
	}
	if _, err := tx.Exec(ctx, `
		UPDATE call_participants
		SET state = 'left', left_at = coalesce(left_at, now()), updated_at = now()
		WHERE call_id = $1 AND state IN ('invited', 'joined')`, callID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	call.Status = callStatusEnded
	call.EndedAt = formatCallTime(endedAt)
	call.EndReason = callEndReasonHangup
	call.RingExpiresAt = ""
	call.Peer = s.callPeer(ctx, tx, call.ChatID, c.UserID)
	if err := s.fanOutCallEvent(ctx, tx, call.ChatID, c.DeviceID, callEventEnd, call, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, call)
}

// --- reads -----------------------------------------------------------------

// GetCall returns one call the caller participated in. While the call is live
// it also returns a fresh LiveKit token for the requesting device, which is how
// a client rejoins after an app restart or a lost create response.
//
//	GET /v1/calls/{id}
func (s *Server) GetCall(w http.ResponseWriter, r *http.Request, c session.Claims) {
	callID := r.PathValue("id")
	if !isULID(callID) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	ctx := r.Context()
	if _, err := s.expireRingingCall(ctx, callID); err != nil {
		slog.Warn("call timeout sweep failed", "err", err.Error())
	}
	call, err := s.scanCall(s.pool.QueryRow(ctx, `
		SELECT `+callSelectColumns+` FROM calls WHERE id = $1`, callID))
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := s.participantState(ctx, s.pool, callID, c.UserID); isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "call not found")
		return
	} else if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	s.respondCall(w, r, c, call)
}

// CallHistory lists the caller's calls, newest first.
//
//	GET /v1/calls/history?before=<call_id>&limit=50
//
// before is an exclusive cursor. The primary form is a call_id (ULID order);
// an RFC 3339 timestamp is also accepted and means "calls started strictly
// before this moment", so a client can page by time without keeping ids.
func (s *Server) CallHistory(w http.ResponseWriter, r *http.Request, c session.Claims) {
	before := strings.TrimSpace(r.URL.Query().Get("before"))
	var (
		beforeID   string
		beforeTime *time.Time
	)
	if before != "" {
		if isULID(before) {
			beforeID = before
		} else if t, err := time.Parse(time.RFC3339, before); err == nil {
			t = t.UTC()
			beforeTime = &t
		} else {
			writeError(w, http.StatusBadRequest, "invalid_before",
				"before must be a call id or an RFC 3339 timestamp")
			return
		}
	}
	limit := callHistoryDefaultLimit
	if raw := r.URL.Query().Get("limit"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 || n > callHistoryMaxLimit {
			writeError(w, http.StatusBadRequest, "invalid_limit", "limit must be 1..100")
			return
		}
		limit = n
	}
	rows, err := s.pool.Query(r.Context(), `
		SELECT c.id, c.chat_id, c.initiator_id, c.kind, c.status,
		       c.started_at, c.answered_at, c.ended_at, coalesce(c.end_reason, ''),
		       peer.id, peer.username, peer.display_name, peer.bio,
		       peer.verified, peer.is_system, peer.avatar_media_id
		FROM calls c
		LEFT JOIN LATERAL (
			SELECT u.id, u.username, u.display_name, u.bio, u.verified, u.is_system,
			       u.avatar_media_id
			FROM chat_members cm JOIN users u ON u.id = cm.user_id
			WHERE cm.chat_id = c.chat_id AND cm.user_id <> $1 AND cm.left_at IS NULL
			ORDER BY cm.user_id LIMIT 1
		) peer ON true
		WHERE (c.initiator_id = $1 OR EXISTS (
			SELECT 1 FROM call_participants p
			WHERE p.call_id = c.id AND p.user_id = $1))
		  AND ($2 = '' OR c.id < $2)
		  AND ($3::timestamptz IS NULL OR c.started_at < $3)
		ORDER BY c.id DESC
		LIMIT $4`, c.UserID, beforeID, beforeTime, limit+1)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	out := []Call{}
	for rows.Next() {
		var (
			call     Call
			started  time.Time
			answered *time.Time
			ended    *time.Time
			peerID   *string
			peerName *string
			peerDisp *string
			peerBio  *string
			peerVer  *bool
			peerSys  *bool
			peerAvat *string
		)
		if err := rows.Scan(&call.ID, &call.ChatID, &call.InitiatorID, &call.Kind, &call.Status,
			&started, &answered, &ended, &call.EndReason,
			&peerID, &peerName, &peerDisp, &peerBio, &peerVer, &peerSys, &peerAvat); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "scan")
			return
		}
		call.StartedAt = formatCallTime(started)
		if answered != nil {
			call.AnsweredAt = formatCallTime(*answered)
		}
		if ended != nil {
			call.EndedAt = formatCallTime(*ended)
		}
		if call.Status == callStatusRinging {
			call.RingExpiresAt = formatCallTime(started.Add(s.callRingTimeout))
		}
		if peerID != nil {
			u := User{
				ID:          *peerID,
				Username:    deref(peerName),
				DisplayName: deref(peerDisp),
				Bio:         deref(peerBio),
				Verified:    peerVer != nil && *peerVer,
				Official:    peerSys != nil && *peerSys,
			}
			u.AvatarURL = avatarPath(peerAvat)
			call.Peer = &u
		}
		out = append(out, call)
	}
	if err := rows.Err(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	hasMore := len(out) > limit
	if hasMore {
		out = out[:limit]
	}
	writeJSON(w, http.StatusOK, map[string]any{"calls": out, "has_more": hasMore})
}

// --- ringing timeout -------------------------------------------------------

// RunCallTimeouts is the background half of the 30-second ringing promise: it
// turns unanswered calls into 'missed' and queues call.end, so both sides hear
// about it even when neither sends another request. The HTTP handlers also run
// a lazy sweep, so correctness does not depend on this goroutine being alive.
func (s *Server) RunCallTimeouts(ctx context.Context) {
	ticker := time.NewTicker(callTimeoutSweepInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if err := s.expireStaleCalls(ctx); err != nil {
				slog.Warn("call timeout sweep failed", "err", err.Error())
			}
		}
	}
}

// expireStaleCalls finds ringing calls older than the timeout and marks them
// missed. The batch is bounded so a long outage is drained gradually instead of
// holding one huge transaction.
func (s *Server) expireStaleCalls(ctx context.Context) error {
	rows, err := s.pool.Query(ctx, `
		SELECT id FROM calls
		WHERE status = 'ringing'
		  AND started_at <= now() - make_interval(secs => $1::double precision)
		ORDER BY started_at
		LIMIT $2`, s.callRingTimeout.Seconds(), callTimeoutSweepBatch)
	if err != nil {
		return err
	}
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		ids = append(ids, id)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	for _, id := range ids {
		if _, err := s.expireRingingCall(ctx, id); err != nil {
			return err
		}
	}
	return nil
}

// expireRingingCall atomically turns one stale ringing call into a missed one
// and queues call.end for every chat member's device. It is safe to call from
// any path concurrently with the real transitions: the row lock plus the
// status='ringing' predicate mean only one side wins.
func (s *Server) expireRingingCall(ctx context.Context, callID string) (bool, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	call, started, err := s.loadCallForUpdate(ctx, tx, callID)
	if isNoRows(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if call.Status != callStatusRinging {
		return false, nil
	}
	if time.Since(started) < s.callRingTimeout {
		return false, nil
	}
	endedAt := time.Now()
	tag, err := tx.Exec(ctx, `
		UPDATE calls SET status = 'missed', ended_at = now(), end_reason = 'timeout'
		WHERE id = $1 AND status = 'ringing'`, callID)
	if err != nil {
		return false, err
	}
	if tag.RowsAffected() == 0 {
		return false, nil
	}
	if _, err := tx.Exec(ctx, `
		UPDATE call_participants
		SET state = CASE WHEN state = 'invited' THEN 'missed' ELSE 'left' END,
		    left_at = coalesce(left_at, now()), updated_at = now()
		WHERE call_id = $1 AND state IN ('invited', 'joined')`, callID); err != nil {
		return false, err
	}
	call.Status = callStatusMissed
	call.EndedAt = formatCallTime(endedAt)
	call.EndReason = callEndReasonTimeout
	call.RingExpiresAt = ""
	// Peer is not set here on purpose: fanOutCallEvent computes it per
	// recipient user, because the caller sees the callee and vice versa.
	// No exceptDevice: the timeout is server-generated and every device of both
	// accounts must learn that the phone stopped ringing.
	if err := s.fanOutCallEvent(ctx, tx, call.ChatID, "", callEventEnd, call, ""); err != nil {
		return false, err
	}
	if err := tx.Commit(ctx); err != nil {
		return false, err
	}
	return true, nil
}
