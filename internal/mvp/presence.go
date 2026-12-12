package mvp

// Presence is split into two layers:
//
//  1. PresenceHub keeps transient state in memory: which accounts currently
//     have at least one live WebSocket, when each was last active, and which
//     typing indicators are currently in flight. Nothing in this file is ever
//     written to PostgreSQL; typing is not a message and must not survive a
//     restart.
//
//  2. decidePresence is the single, pure place where privacy is enforced. Both
//     GET /v1/users/{id}/presence and the realtime presence broadcast go
//     through it, so the API and the socket can never drift apart.
//
// The hub does not know about chats or contacts. Callers resolve recipients and
// per-viewer facts from the database, then use the hub to write frames to live
// connections only.
//
// Cross-process limitation (Redis pub/sub is NOT implemented). The hub is
// deliberately process-local, and this repository has no Redis client
// dependency; adding one would make it mandatory for every deployment, which is
// not acceptable for an optional scaling feature. The exact consequences when
// more than one backend process is running:
//
//   - IsOnline and LastActive only see sockets accepted by this process, so
//     GET /v1/users/{id}/presence can answer "offline" for an account that is
//     demonstrably online on another process.
//   - online/offline transitions and typing frames are fanned out only to chat
//     members attached to this process. A viewer connected elsewhere receives
//     nothing; the sender's own process is the only one that fans out.
//   - users.last_seen_at lives in PostgreSQL and is shared, so the coarse
//     last-seen part of the REST view still converges across processes.
//
// The intended extension point is a Redis pub/sub channel carrying minimal
// change notifications ("presence changed for user X", "typing in chat Y for
// user Z"), published right after the local fan-out in publishPresenceChange
// and handleTypingFrame; every process then re-runs those functions for its own
// local sockets. Per-viewer filtering must stay receiver-side: contacts, blocks
// and exceptions are database facts, and the publishing process does not know
// how a viewer on another process is allowed to see the target. Wiring this
// behind NEXUS_REDIS_URL would also have to merge online sets from all
// processes to fix IsOnline. Until that exists, the supported deployment is one
// backend process (or sticky routing by account, with the caveats above).

import (
	"errors"
	"sort"
	"strconv"
	"sync"
	"time"
)

const (
	// presenceTypingTTL matches the expires_at the client is told: a typing
	// bubble disappears on its own ~6 seconds after the last keystroke.
	presenceTypingTTL = 6 * time.Second

	// presenceTypingRefresh is how long an identical kind stays collapsed
	// before it is fanned out again. Receivers only keep a bubble for the 6s
	// expires_at of the last frame they saw, so a sender who keeps typing must
	// produce a fresh frame before that lapses; at the same time a keystroke
	// every 100ms must not become a broadcast every 100ms.
	presenceTypingRefresh = presenceTypingTTL / 2

	// presenceTypingKindNone is the wire value for "stopped": the receiver
	// must drop any bubble for this chat immediately. It is also accepted on
	// the client->server side as an explicit stop, together with action=stop.
	presenceTypingKindNone = "none"

	// defaultPresenceIdleTimeout is how long the realtime socket may stay
	// completely silent before the server decides the device is gone: the
	// client sends presence_ping every ~25s, so three missed beats mean the
	// connection is dead even when TCP has not noticed yet.
	defaultPresenceIdleTimeout = 90 * time.Second

	// presencePersistEvery bounds users.last_seen_at writes while an account is
	// online. The exact value is served from memory in the meantime.
	presencePersistEvery = 30 * time.Second
)

var (
	errPresenceDeliveryOnly = errors.New("presence connection is delivery-only")
	errPresenceConnClosing  = errors.New("presence connection is closing")
)

type presenceConn struct {
	id       string
	userID   string
	deviceID string
	// send is nil for the outbox WebSocket: that socket participates in
	// presence (it proves the device is reachable) but its wire protocol
	// carries sequenced events only, so ephemeral frames must not be written
	// to it.
	send func([]byte) error

	mu     sync.Mutex
	closed bool
}

func (c *presenceConn) trySend(frame []byte) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return errPresenceConnClosing
	}
	if c.send == nil {
		return errPresenceDeliveryOnly
	}
	if err := c.send(frame); err != nil {
		c.closed = true
		return err
	}
	return nil
}

func (c *presenceConn) close() {
	c.mu.Lock()
	c.closed = true
	c.mu.Unlock()
}

// PresenceHub is the in-memory registry of live sockets and typing indicators.
type PresenceHub struct {
	mu          sync.Mutex
	conns       map[string]*presenceConn
	byUser      map[string]map[string]*presenceConn
	lastActive  map[string]time.Time
	lastPersist map[string]time.Time
	typing      map[typingKey]typingState
	nextID      uint64
	now         func() time.Time
	idle        time.Duration
}

type typingKey struct {
	userID string
	chatID string
}

type typingState struct {
	kind      string
	expiresAt time.Time
	// lastBroadcast is when receivers were last told about this indicator; it
	// throttles identical-kind refreshes to presenceTypingRefresh.
	lastBroadcast time.Time
}

func NewPresenceHub() *PresenceHub {
	return &PresenceHub{
		conns:       make(map[string]*presenceConn),
		byUser:      make(map[string]map[string]*presenceConn),
		lastActive:  make(map[string]time.Time),
		lastPersist: make(map[string]time.Time),
		typing:      make(map[typingKey]typingState),
		now:         time.Now,
		idle:        defaultPresenceIdleTimeout,
	}
}

// Add registers one socket. send is nil for delivery-only sockets. The second
// return value is true when this is the account's first live socket, which is
// the only moment callers should broadcast an "online" transition.
func (h *PresenceHub) Add(userID, deviceID string, send func([]byte) error) (*presenceConn, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.nextID++
	c := &presenceConn{
		id:       "pc-" + strconv.FormatUint(h.nextID, 10),
		userID:   userID,
		deviceID: deviceID,
		send:     send,
	}
	wasOnline := len(h.byUser[userID]) > 0
	h.conns[c.id] = c
	if h.byUser[userID] == nil {
		h.byUser[userID] = make(map[string]*presenceConn)
	}
	h.byUser[userID][c.id] = c
	h.lastActive[userID] = h.now()
	return c, !wasOnline
}

// Remove unregisters a socket. The second return value is true when it was the
// account's last socket, i.e. when an "offline" transition has to be published.
// Typing indicators of a user who is no longer reachable are dropped at once.
func (h *PresenceHub) Remove(c *presenceConn) bool {
	if c == nil {
		return false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if _, ok := h.conns[c.id]; !ok {
		return false
	}
	delete(h.conns, c.id)
	userConns := h.byUser[c.userID]
	delete(userConns, c.id)
	if len(userConns) > 0 {
		return false
	}
	delete(h.byUser, c.userID)
	for key := range h.typing {
		if key.userID == c.userID {
			delete(h.typing, key)
		}
	}
	return true
}

// Touch records activity. Called on connect, on any inbound frame and on
// presence_ping.
func (h *PresenceHub) Touch(userID string) {
	h.mu.Lock()
	h.lastActive[userID] = h.now()
	h.mu.Unlock()
}

// LastActive returns the in-memory activity moment, which is fresher than
// users.last_seen_at while the account is online.
func (h *PresenceHub) LastActive(userID string) (time.Time, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	t, ok := h.lastActive[userID]
	return t, ok
}

// IsOnline reports whether at least one live socket exists.
func (h *PresenceHub) IsOnline(userID string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.byUser[userID]) > 0
}

// OnlineDevices lists the distinct devices of an account with a live socket.
func (h *PresenceHub) OnlineDevices(userID string) []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	seen := make(map[string]struct{}, len(h.byUser[userID]))
	for _, c := range h.byUser[userID] {
		seen[c.deviceID] = struct{}{}
	}
	out := make([]string, 0, len(seen))
	for id := range seen {
		out = append(out, id)
	}
	sort.Strings(out)
	return out
}

// SendToUser writes an ephemeral frame to every realtime socket of one account.
// Delivery-only sockets are skipped, not failed: a device that only listens on
// the outbox socket is still online, it just cannot receive ephemeral frames.
// The number of sockets actually written to is returned.
func (h *PresenceHub) SendToUser(userID string, frame []byte) int {
	h.mu.Lock()
	conns := make([]*presenceConn, 0, len(h.byUser[userID]))
	for _, c := range h.byUser[userID] {
		if c.send != nil {
			conns = append(conns, c)
		}
	}
	h.mu.Unlock()
	sent := 0
	for _, c := range conns {
		if err := c.trySend(frame); err == nil {
			sent++
		}
	}
	return sent
}

// SendToUsers writes one frame to a set of accounts. Accounts are deduplicated
// by the caller; the frame is marshalled once, not per recipient.
func (h *PresenceHub) SendToUsers(userIDs []string, frame []byte) int {
	sent := 0
	for _, userID := range userIDs {
		sent += h.SendToUser(userID, frame)
	}
	return sent
}

// NoteTyping records a typing keystroke and reports the expiry the client must
// use, plus whether this is worth broadcasting. Repeating the same kind while
// the previous indicator is still live only extends it; it is re-fanned out once
// presenceTypingRefresh has passed so a receiver's 6-second bubble does not
// lapse while the sender is still typing. Alternating kinds (text -> voice ->
// text) is a normal switch between text and a voice note and is broadcast.
func (h *PresenceHub) NoteTyping(userID, chatID, kind string) (time.Time, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.now()
	h.pruneTypingLocked(now)
	key := typingKey{userID: userID, chatID: chatID}
	if state, ok := h.typing[key]; ok && state.kind == kind {
		state.expiresAt = now.Add(presenceTypingTTL)
		if now.Sub(state.lastBroadcast) < presenceTypingRefresh {
			h.typing[key] = state
			return state.expiresAt, false
		}
		state.lastBroadcast = now
		h.typing[key] = state
		return state.expiresAt, true
	}
	state := typingState{kind: kind, expiresAt: now.Add(presenceTypingTTL), lastBroadcast: now}
	h.typing[key] = state
	return state.expiresAt, true
}

// StopTyping drops a live indicator because the client explicitly said it
// stopped (kind=none or action=stop). Receivers must remove the bubble at once;
// the returned moment is what the stop frame carries as expires_at, so a client
// that only understands the expiry-based contract still clears the bubble. A
// false return means nothing was live: there is nothing to broadcast, which is
// also what makes repeated stops cheap.
func (h *PresenceHub) StopTyping(userID, chatID string) (time.Time, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.now()
	h.pruneTypingLocked(now)
	key := typingKey{userID: userID, chatID: chatID}
	if _, ok := h.typing[key]; !ok {
		return now, false
	}
	delete(h.typing, key)
	return now, true
}

// TypingState exposes the current indicator for diagnostics and tests. Expired
// entries are pruned first, which is what makes "auto-expire" observable.
func (h *PresenceHub) TypingState(userID, chatID string) (kind string, expiresAt time.Time, ok bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.pruneTypingLocked(h.now())
	state, ok := h.typing[typingKey{userID: userID, chatID: chatID}]
	return state.kind, state.expiresAt, ok
}

// ActiveTypingCount returns the number of live indicators after pruning.
func (h *PresenceHub) ActiveTypingCount() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.pruneTypingLocked(h.now())
	return len(h.typing)
}

func (h *PresenceHub) pruneTypingLocked(now time.Time) {
	for key, state := range h.typing {
		if !state.expiresAt.After(now) {
			delete(h.typing, key)
		}
	}
}

// DueForPersist throttles users.last_seen_at writes while an account stays
// online. True means the caller should write the current timestamp.
func (h *PresenceHub) DueForPersist(userID string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.now()
	if last, ok := h.lastPersist[userID]; ok && now.Sub(last) < presencePersistEvery {
		return false
	}
	h.lastPersist[userID] = now
	return true
}

// SetIdleTimeout is used by tests to shorten the realtime socket heartbeat
// timeout. Values <= 0 are ignored.
func (h *PresenceHub) SetIdleTimeout(d time.Duration) {
	if d <= 0 {
		return
	}
	h.mu.Lock()
	h.idle = d
	h.mu.Unlock()
}

func (h *PresenceHub) IdleTimeout() time.Duration {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.idle
}

// --- privacy decision ------------------------------------------------------

// Coarse last-seen buckets. They intentionally say nothing precise: "recently"
// means the last hour, not the last minute, so a shadowed presence cannot be
// used to reconstruct exact activity.
const (
	presenceCoarseRecently = "recently"
	presenceCoarseToday    = "today"
	presenceCoarseWeek     = "week"
	presenceCoarseLongAgo  = "long_ago"
)

// presenceVisibilityInput is every fact the server needs before it decides what
// one requester may see about one target. It is a value type so the decision is
// trivially testable without a database, network or clock.
type presenceVisibilityInput struct {
	Privacy   string // target's users.presence_privacy
	Exception string // target's exception about the requester: "always", "never" or ""
	IsContact bool   // requester is in the target's contacts
	IsSelf    bool   // requester is looking at their own presence
	Blocked   bool   // either side blocked the other
	Online    bool   // target currently has a live socket
	LastSeen  *time.Time
	Now       time.Time
}

type presenceView struct {
	Status         string // "online" or "offline"
	LastSeenAt     *time.Time
	LastSeenCoarse string
}

// decidePresence is the single privacy gate. Rules, in order:
//
//	blocked                       -> offline, nothing else
//	self                          -> exact
//	exception "never"             -> offline + coarse bucket
//	exception "always"            -> exact
//	all                           -> exact
//	contacts + requester known    -> exact
//	contacts + unknown requester  -> offline + coarse bucket
//	nobody                        -> online/offline + coarse bucket, no exact time
//	anything unknown              -> fail closed: offline + coarse bucket
//
// "contacts" means the requester is in the *target's* contact list. The
// requester's own list is irrelevant: visibility is the target's to grant.
func decidePresence(in presenceVisibilityInput) presenceView {
	if in.Blocked {
		if in.IsSelf {
			return fullPresenceView(in)
		}
		return presenceView{Status: "offline"}
	}
	if in.IsSelf {
		return fullPresenceView(in)
	}
	switch in.Exception {
	case "never":
		return presenceView{Status: "offline", LastSeenCoarse: coarseLastSeen(in.LastSeen, in.Now)}
	case "always":
		return fullPresenceView(in)
	}
	switch in.Privacy {
	case "all":
		return fullPresenceView(in)
	case "contacts":
		if in.IsContact {
			return fullPresenceView(in)
		}
		return presenceView{Status: "offline", LastSeenCoarse: coarseLastSeen(in.LastSeen, in.Now)}
	case "nobody":
		return presenceView{Status: presenceStatus(in.Online), LastSeenCoarse: coarseLastSeen(in.LastSeen, in.Now)}
	default:
		return presenceView{Status: "offline", LastSeenCoarse: coarseLastSeen(in.LastSeen, in.Now)}
	}
}

func fullPresenceView(in presenceVisibilityInput) presenceView {
	view := presenceView{Status: presenceStatus(in.Online)}
	if in.LastSeen != nil && !in.LastSeen.IsZero() {
		exact := in.LastSeen.UTC()
		view.LastSeenAt = &exact
	}
	return view
}

func presenceStatus(online bool) string {
	if online {
		return "online"
	}
	return "offline"
}

func coarseLastSeen(lastSeen *time.Time, now time.Time) string {
	if lastSeen == nil || lastSeen.IsZero() {
		return ""
	}
	age := now.Sub(*lastSeen)
	if age < 0 {
		age = 0
	}
	switch {
	case age < time.Hour:
		return presenceCoarseRecently
	case age < 24*time.Hour:
		return presenceCoarseToday
	case age < 7*24*time.Hour:
		return presenceCoarseWeek
	default:
		return presenceCoarseLongAgo
	}
}
