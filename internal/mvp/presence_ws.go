package mvp

// Realtime presence and typing socket.
//
// The outbox WebSocket (/v1/ws) carries sequenced, durable events. Ephemeral
// frames must never enter that stream: a typing bubble or an online/offline
// transition is worthless a minute later, and giving it a device seq would
// force every client to acknowledge something it should simply drop. This
// endpoint is therefore a separate, ticket-authenticated WebSocket:
//
//	client -> server
//	  {"type":"presence_ping"}
//	  {"type":"typing","chat_id":"<ulid>","kind":"text"|"voice"|"photo"}
//	  {"type":"typing","chat_id":"<ulid>","kind":"none"}            // explicit stop
//	  {"type":"typing","chat_id":"<ulid>","action":"stop"}          // explicit stop
//
//	server -> client
//	  {"type":"ready","user_id":"...","heartbeat_seconds":90,"typing_ttl_seconds":6}
//	  {"type":"presence","user_id":"...","status":"online"|"offline",
//	   "last_seen_at":"<RFC3339>","last_seen_coarse":"recently|today|week|long_ago"}
//	  {"type":"typing","user_id":"...","chat_id":"...","kind":"text",
//	   "action":"start","expires_at":"<RFC3339>"}
//	  {"type":"typing","user_id":"...","chat_id":"...","kind":"none",
//	   "action":"stop","expires_at":"<RFC3339 stop moment>"}
//	  {"type":"presence_pong","server_time":"<RFC3339>"}
//	  {"type":"error","code":"...","detail":"..."}
//
// "kind":"voice" means the sender is recording a voice note; photo means a
// photo/attachment is being picked. The stop frame is only fanned out when an
// indicator was actually live (repeated stops are silently deduplicated), and
// its expires_at is the stop moment rather than stop+6s: clients that implement
// the explicit action remove the bubble at once, while an older client that
// only knows expires_at sees an already-expired indicator and clears it too.
//
// Presence events are pushed only to accounts that share a chat with the user
// whose state changed, and only for accounts that are online; the per-viewer
// payload is filtered by target privacy and exceptions exactly like the REST
// endpoint. Typing frames are pushed to the other members of the chat who have
// a live realtime socket. Neither is written to PostgreSQL or to an outbox.
//
// Heartbeat: after presenceIdleTimeout without a single frame the server closes
// the socket and publishes an offline transition. Clients should send
// presence_ping every ~25 seconds; the ready frame tells them the exact limit.

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"

	"github.com/nexusgram/nexus/internal/session"
)

const (
	presenceWriteTimeout = 5 * time.Second

	// presenceTypingBurst limits how often one socket may fan a typing event
	// out to a whole group. The hub already collapses repeated same-kind
	// events; this stops a client from cycling text/voice/photo to spam.
	presenceTypingBurst  = 20
	presenceTypingWindow = 10 * time.Second
)

type clientPresenceFrame struct {
	Type   string `json:"type"`
	ChatID string `json:"chat_id"`
	Kind   string `json:"kind"`
	Action string `json:"action"`
}

type typingEvent struct {
	Type      string `json:"type"`
	UserID    string `json:"user_id"`
	ChatID    string `json:"chat_id"`
	Kind      string `json:"kind"`
	Action    string `json:"action,omitempty"`
	ExpiresAt string `json:"expires_at"`
}

type presenceErrorEvent struct {
	Type   string `json:"type"`
	Code   string `json:"code"`
	Detail string `json:"detail,omitempty"`
}

// presenceSocket serialises writes to one realtime connection. The hub may
// deliver a presence frame from another account's handler while this socket's
// own read loop is answering a ping; coder/websocket allows only one concurrent
// writer, so every write goes through this mutex.
type presenceSocket struct {
	conn   *websocket.Conn
	mu     sync.Mutex
	closed bool
}

func (p *presenceSocket) writeFrame(frame []byte) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return errPresenceConnClosing
	}
	ctx, cancel := context.WithTimeout(context.Background(), presenceWriteTimeout)
	defer cancel()
	if err := p.conn.Write(ctx, websocket.MessageText, frame); err != nil {
		p.closed = true
		return err
	}
	return nil
}

func (p *presenceSocket) close() {
	p.mu.Lock()
	p.closed = true
	p.mu.Unlock()
}

// PresenceWS upgrades GET /v1/ws/presence. Authentication reuses the single-use
// ws ticket of the outbox socket, so no long-lived token ever appears in a URL.
func (s *Server) PresenceWS(w http.ResponseWriter, r *http.Request) {
	ticket := r.URL.Query().Get("ticket")
	if ticket == "" {
		writeError(w, http.StatusUnauthorized, "unauthorized", "ticket is required")
		return
	}
	claims, err := s.sessions.ConsumeWSTicket(r.Context(), ticket)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "ticket is invalid, expired or already used")
		return
	}
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: true, // mobile clients do not send Origin
		OriginPatterns:     []string{"*"},
	})
	if err != nil {
		slog.Warn("presence ws accept", "err", err)
		return
	}
	defer conn.CloseNow()

	sock := &presenceSocket{conn: conn}
	pc, becameOnline := s.presence.Add(claims.UserID, claims.DeviceID, sock.writeFrame)
	s.presence.Touch(claims.UserID)
	s.persistLastSeen(r.Context(), claims.UserID)
	if becameOnline {
		s.publishPresenceChange(claims.UserID, true)
	}
	defer func() {
		sock.close()
		if s.presence.Remove(pc) {
			// The request context is already dying when a read error brought us
			// here, so the final last_seen write gets its own short context.
			s.persistLastSeenDetached(claims.UserID)
			s.publishPresenceChange(claims.UserID, false)
		}
	}()

	idle := s.presence.IdleTimeout()
	ready, _ := json.Marshal(map[string]any{
		"type":               "ready",
		"user_id":            claims.UserID,
		"heartbeat_seconds":  int(idle.Seconds()),
		"typing_ttl_seconds": int(presenceTypingTTL.Seconds()),
	})
	if sock.writeFrame(ready) != nil {
		return
	}

	var typingLimiter presenceTypingLimiter
	for {
		readCtx, cancel := context.WithTimeout(r.Context(), idle)
		_, data, err := conn.Read(readCtx)
		cancel()
		if err != nil {
			return
		}
		s.presence.Touch(claims.UserID)
		if s.presence.DueForPersist(claims.UserID) {
			s.persistLastSeenDetached(claims.UserID)
		}
		var frame clientPresenceFrame
		if err := json.Unmarshal(data, &frame); err != nil {
			_ = sock.writeFrame(marshalPresenceError("invalid_frame", "frame is not valid json"))
			continue
		}
		switch frame.Type {
		case "presence_ping":
			pong, _ := json.Marshal(map[string]any{
				"type":        "presence_pong",
				"server_time": time.Now().UTC().Format(time.RFC3339),
			})
			_ = sock.writeFrame(pong)
		case "typing":
			if !typingLimiter.allow(time.Now()) {
				continue
			}
			if code, err := s.handleTypingFrame(r.Context(), claims, frame); err != nil {
				_ = sock.writeFrame(marshalPresenceError(code, err.Error()))
			}
		default:
			_ = sock.writeFrame(marshalPresenceError("unknown_type", "unsupported client frame type"))
		}
	}
}

// presenceTypingLimiter is a tiny per-connection token bucket. It lives on the
// stack of one socket handler, so no cleanup is needed when the socket dies.
type presenceTypingLimiter struct {
	windowStart time.Time
	count       int
}

func (l *presenceTypingLimiter) allow(now time.Time) bool {
	if l.windowStart.IsZero() || now.Sub(l.windowStart) >= presenceTypingWindow {
		l.windowStart = now
		l.count = 0
	}
	l.count++
	return l.count <= presenceTypingBurst
}

// handleTypingFrame validates one typing intent and fans it out. A frame is
// either a start/refresh ("kind":"text"|"voice"|"photo") or an explicit stop
// ("kind":"none" or "action":"stop"). The returned code is a machine-readable
// error for the sender; err is nil when the frame was handled (including the
// deduplicated case, which is deliberately silent).
func (s *Server) handleTypingFrame(ctx context.Context, claims session.Claims, frame clientPresenceFrame) (string, error) {
	if !isULID(frame.ChatID) {
		return "invalid_request", presenceValidationError("chat_id is required")
	}
	stop := frame.Kind == presenceTypingKindNone || frame.Action == "stop"
	if !stop {
		switch frame.Action {
		case "", "start", "typing":
		default:
			return "invalid_action", presenceValidationError("action must be start or stop")
		}
		switch frame.Kind {
		case "text", "voice", "photo":
		default:
			return "invalid_kind", presenceValidationError("kind must be text, voice, photo or none")
		}
	}
	queryCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	var role string
	err := s.pool.QueryRow(queryCtx, `
		SELECT role FROM chat_members
		WHERE chat_id = $1 AND user_id = $2 AND left_at IS NULL`,
		frame.ChatID, claims.UserID).Scan(&role)
	if isNoRows(err) {
		return "forbidden", presenceValidationError("not a member of this chat")
	}
	if err != nil {
		return "internal", presenceValidationError("could not verify chat membership")
	}
	if role == "banned" {
		return "forbidden", presenceValidationError("not a member of this chat")
	}

	var event typingEvent
	if stop {
		stoppedAt, live := s.presence.StopTyping(claims.UserID, frame.ChatID)
		if !live {
			// Nothing was live: a repeated stop must not cost a fan-out.
			return "", nil
		}
		event = typingEvent{
			Type:      "typing",
			UserID:    claims.UserID,
			ChatID:    frame.ChatID,
			Kind:      presenceTypingKindNone,
			Action:    "stop",
			ExpiresAt: stoppedAt.UTC().Format(time.RFC3339),
		}
	} else {
		expiresAt, fresh := s.presence.NoteTyping(claims.UserID, frame.ChatID, frame.Kind)
		if !fresh {
			// The same indicator is already live for this chat and receivers
			// were told recently enough. Refreshing its expiry is enough;
			// re-fanning every keystroke would turn typing into spam.
			return "", nil
		}
		event = typingEvent{
			Type:      "typing",
			UserID:    claims.UserID,
			ChatID:    frame.ChatID,
			Kind:      frame.Kind,
			Action:    "start",
			ExpiresAt: expiresAt.UTC().Format(time.RFC3339),
		}
	}
	recipients, err := s.typingRecipients(queryCtx, frame.ChatID, claims.UserID)
	if err != nil {
		return "internal", presenceValidationError("could not resolve chat members")
	}
	raw, err := json.Marshal(event)
	if err != nil {
		return "internal", presenceValidationError("could not encode typing event")
	}
	// Ephemeral by construction: this write goes to live sockets only.
	s.presence.SendToUsers(recipients, raw)
	return "", nil
}

// typingRecipients returns the other members of a chat. The sender is excluded
// on purpose: a person does not need to be told that they are typing.
func (s *Server) typingRecipients(ctx context.Context, chatID, senderID string) ([]string, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT user_id FROM chat_members
		WHERE chat_id = $1 AND left_at IS NULL AND user_id <> $2`,
		chatID, senderID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []string{}
	for rows.Next() {
		var userID string
		if err := rows.Scan(&userID); err != nil {
			return nil, err
		}
		out = append(out, userID)
	}
	return out, rows.Err()
}

func marshalPresenceError(code, detail string) []byte {
	raw, _ := json.Marshal(presenceErrorEvent{Type: "error", Code: code, Detail: detail})
	return raw
}
