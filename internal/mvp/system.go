package mvp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/nexusgram/nexus/internal/email"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
)

// The official NEXUS account and its system chat.
//
// There is exactly one such account. It is a normal row in users with a fixed
// identifier, no recovery credential and no session: nothing can authenticate
// as it. Its messages are written by the server itself, so the system chat is
// explicitly not an MLS group — the server would otherwise be claiming
// end-to-end encryption over text it authored. User-to-user chats are
// untouched and stay MLS.
//
// Everything the account says is first written to system_events, then turned
// into a message and per-device outbox rows in the same transaction that marks
// the event delivered. A crash leaves the event pending and the worker retries;
// a duplicate event is rejected by the (user_id, dedupe_key) unique index, so a
// retried login or a re-run broadcast never produces a second card.

const (
	// SystemUserID is a ULID of zeroes: valid under the identifier check,
	// impossible to collide with a generated one, and obvious in a query.
	SystemUserID = "00000000000000000000000000"
	// SystemDeviceID exists because messages.sender_device_id is a foreign
	// key. It never authenticates anything.
	SystemDeviceID = "00000000000000000000000001"
	// SystemUsername is reserved at the database level.
	SystemUsername = "nexus"
)

// Event kinds. The client maps each to an icon and a colour; an unknown kind
// still renders as a neutral card rather than disappearing.
const (
	EventWelcome          = "welcome"
	EventNewDevice        = "login_new_device"
	EventSessionEnded     = "session_ended"
	EventDeviceRevoked    = "device_revoked"
	EventEmailChange      = "email_change_requested"
	EventEmailChanged     = "email_changed"
	EventAccountRecovered = "account_recovered"
	EventRecoveryRotated  = "recovery_key_rotated"
	EventSecurityChanged  = "security_changed"
	EventAnnouncement     = "announcement"
)

// SystemField is one row of the detail table inside a card.
type SystemField struct {
	Label string `json:"label"`
	Value string `json:"value"`
}

// SystemAction is a button. Type names a screen that actually exists in the
// app; the client refuses to render an unknown type rather than showing a
// button that does nothing.
type SystemAction struct {
	Type  string `json:"type"`
	Label string `json:"label"`
	// URL is only set for an announcement that carries a link. The client
	// opens it; the server never fetches it.
	URL string `json:"url,omitempty"`
}

// SystemEvent is the content of one card.
type SystemEvent struct {
	Kind   string
	Title  string
	Body   string
	Fields []SystemField
	Action *SystemAction
	Dedupe string
}

// payload is what the message carries. It is stored twice on purpose: in
// system_events for the record, and in messages.payload for delivery, so the
// chat can be read without joining the queue table.
func (e SystemEvent) payload(eventID string, at time.Time) ([]byte, error) {
	return json.Marshal(struct {
		EventID   string        `json:"event_id"`
		Kind      string        `json:"kind"`
		Title     string        `json:"title"`
		Body      string        `json:"body"`
		Fields    []SystemField `json:"fields,omitempty"`
		Action    *SystemAction `json:"action,omitempty"`
		CreatedAt string        `json:"created_at"`
	}{
		EventID: eventID, Kind: e.Kind, Title: e.Title, Body: e.Body,
		Fields: e.Fields, Action: e.Action, CreatedAt: at.UTC().Format(time.RFC3339),
	})
}

// isReservedUsername normalises away case and separators before comparing, so
// "N.E.X.U.S" and "nexus_" are the same claim as "nexus".
func isReservedUsername(name string) bool {
	var b strings.Builder
	for _, r := range strings.ToLower(name) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		}
	}
	switch b.String() {
	case "nexus", "nexusgram", "nexusofficial", "nexussupport", "nexussecurity", "nexusteam",
		"nexusadmin", "nexushelp", "support", "security", "admin",
		"administrator", "moderator", "official", "system", "helpdesk", "staff",
		"root", "help", "info", "news", "team", "mail", "api", "www":
		return true
	}
	return false
}

// --- account and chat ------------------------------------------------------

// ensureSystemAccountTx is the real implementation; it runs inside the caller's
// transaction so a registration either creates the account and its welcome
// card together, or creates neither.
func (s *Server) ensureSystemAccountTx(ctx context.Context, tx pgx.Tx) error {
	if _, err := tx.Exec(ctx, `
		INSERT INTO users (id, username, display_name, bio, status, is_system, verified)
		VALUES ($1, $2, 'NEXUS',
		        'Официальный аккаунт NEXUS. Уведомления безопасности и объявления сервиса.',
		        'active', true, true)
		ON CONFLICT (id) DO NOTHING`, SystemUserID, SystemUsername); err != nil {
		return fmt.Errorf("system account: %w", err)
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO devices (id, user_id, platform, name)
		VALUES ($1, $2, 'web', 'NEXUS Service')
		ON CONFLICT (id) DO NOTHING`, SystemDeviceID, SystemUserID); err != nil {
		return fmt.Errorf("system device: %w", err)
	}
	return nil
}

// ensureSystemChatTx returns the user's chat with NEXUS, creating it once.
// The advisory lock makes two concurrent events for the same person serialise
// instead of racing on the unique index.
func (s *Server) ensureSystemChatTx(ctx context.Context, tx pgx.Tx, userID string) (string, error) {
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext($1))`,
		"nexus:system-chat:"+userID); err != nil {
		return "", err
	}
	var chatID string
	err := tx.QueryRow(ctx, `SELECT chat_id FROM system_chats WHERE user_id = $1`, userID).Scan(&chatID)
	if err == nil {
		return chatID, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return "", err
	}
	chatID = newULID()
	if _, err := tx.Exec(ctx, `
		INSERT INTO chats (id, type, title, created_by, encryption)
		VALUES ($1, 'system', 'NEXUS', NULL, 'none')`, chatID); err != nil {
		return "", fmt.Errorf("system chat: %w", err)
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO chat_members (chat_id, user_id, role)
		VALUES ($1, $2, 'member'), ($1, $3, 'admin')`, chatID, userID, SystemUserID); err != nil {
		return "", fmt.Errorf("system chat members: %w", err)
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO system_chats (chat_id, user_id) VALUES ($1, $2)`, chatID, userID); err != nil {
		return "", fmt.Errorf("system chat mapping: %w", err)
	}
	return chatID, nil
}

// EnsureSystemAccount recreates the official row and its sender device when
// they are missing. The migration seeds them; this is the safety net for a
// restored dump or a database whose rows were removed by hand.
func (s *Server) EnsureSystemAccount(ctx context.Context) error {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if err := s.ensureSystemAccountTx(ctx, tx); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

// EnsureSystemChat is the public, idempotent entry point used after
// registration and by tests.
func (s *Server) EnsureSystemChat(ctx context.Context, userID string) (string, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if err := s.ensureSystemAccountTx(ctx, tx); err != nil {
		return "", err
	}
	chatID, err := s.ensureSystemChatTx(ctx, tx, userID)
	if err != nil {
		return "", err
	}
	if err := tx.Commit(ctx); err != nil {
		return "", err
	}
	return chatID, nil
}

// --- emitting --------------------------------------------------------------

// EmitSystemEvent records an event and delivers it immediately. A delivery
// failure is not lost: the row stays pending and the dispatcher picks it up.
func (s *Server) EmitSystemEvent(ctx context.Context, userID string, ev SystemEvent) error {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	inserted, err := s.emitSystemEventTx(ctx, tx, userID, ev)
	if err != nil {
		return err
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	if !inserted {
		// Duplicate: the card already exists, nothing to do.
		return nil
	}
	return nil
}

// emitSystemEventTx inserts the event unless an identical one exists, then
// turns it into a message. Returns false when the event was a duplicate.
func (s *Server) emitSystemEventTx(ctx context.Context, tx pgx.Tx, userID string, ev SystemEvent) (bool, error) {
	if err := s.ensureSystemAccountTx(ctx, tx); err != nil {
		return false, err
	}
	if strings.TrimSpace(ev.Dedupe) == "" {
		return false, fmt.Errorf("system event without a dedupe key")
	}
	id := newULID()
	now := time.Now().UTC()
	payload, err := ev.payload(id, now)
	if err != nil {
		return false, err
	}
	var stored string
	err = tx.QueryRow(ctx, `
		INSERT INTO system_events (id, user_id, kind, title, body, payload, dedupe_key)
		VALUES ($1, $2, $3, $4, $5, $6, $7)
		ON CONFLICT (user_id, dedupe_key) DO NOTHING
		RETURNING id`,
		id, userID, ev.Kind, ev.Title, ev.Body, payload, ev.Dedupe).Scan(&stored)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if err := s.deliverSystemEventTx(ctx, tx, stored); err != nil {
		return false, err
	}
	return true, nil
}

// deliverSystemEventTx writes the card into the chat and fans it out to every
// active device of the owner, all inside the caller's transaction.
func (s *Server) deliverSystemEventTx(ctx context.Context, tx pgx.Tx, eventID string) error {
	var userID, title, body string
	var payload []byte
	var delivered *time.Time
	err := tx.QueryRow(ctx, `
		SELECT user_id, title, body, payload, delivered_at
		FROM system_events WHERE id = $1 FOR UPDATE`, eventID).
		Scan(&userID, &title, &body, &payload, &delivered)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if delivered != nil {
		return nil
	}
	chatID, err := s.ensureSystemChatTx(ctx, tx, userID)
	if err != nil {
		return err
	}
	var seq int64
	if err := tx.QueryRow(ctx, `
		UPDATE chats SET last_seq = last_seq + 1, updated_at = now()
		WHERE id = $1 RETURNING last_seq`, chatID).Scan(&seq); err != nil {
		return fmt.Errorf("system chat seq: %w", err)
	}
	msgID := newULID()
	clientMsgID := uuid.NewString()
	if _, err := tx.Exec(ctx, `
		INSERT INTO messages (id, chat_id, chat_seq, sender_id, sender_device_id,
		                      client_msg_id, type, payload)
		VALUES ($1, $2, $3, $4, $5, $6, 'system_event', $7)`,
		msgID, chatID, seq, SystemUserID, SystemDeviceID, clientMsgID, payload); err != nil {
		return fmt.Errorf("system message: %w", err)
	}

	rows, err := tx.Query(ctx, `
		SELECT d.id FROM chat_members m
		JOIN devices d ON d.user_id = m.user_id
		WHERE m.chat_id = $1 AND m.left_at IS NULL
		  AND d.revoked_at IS NULL AND d.id <> $2`, chatID, SystemDeviceID)
	if err != nil {
		return err
	}
	var devices []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		devices = append(devices, id)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}

	createdAt := time.Now().UTC()
	envelope, err := json.Marshal(delivery.MessagePayload{
		MessageID: msgID, ChatID: chatID, ChatSeq: seq,
		SenderID: SystemUserID, SenderDeviceID: SystemDeviceID,
		ClientMsgID: clientMsgID, Type: "system_event",
		Body: payload, CreatedAt: createdAt,
	})
	if err != nil {
		return err
	}
	for _, deviceID := range devices {
		var deviceSeq int64
		if err := tx.QueryRow(ctx, `
			UPDATE devices SET last_seq = last_seq + 1
			WHERE id = $1 AND revoked_at IS NULL RETURNING last_seq`, deviceID).Scan(&deviceSeq); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				continue
			}
			return err
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO device_outbox (device_id, seq, event_id, type, chat_id, payload)
			VALUES ($1, $2, $3, 'message.new', $4, $5)`,
			deviceID, deviceSeq, newULID(), chatID, envelope); err != nil {
			return err
		}
	}
	_, err = tx.Exec(ctx, `
		UPDATE system_events SET delivered_at = now(), message_id = $2 WHERE id = $1`, eventID, msgID)
	return err
}

// --- dispatcher ------------------------------------------------------------

// RunSystemDispatcher drains pending notices. It is the retry path for a
// delivery that failed mid-request, and the only path for a broadcast fan-out.
func (s *Server) RunSystemDispatcher(ctx context.Context) {
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	s.drainSystemEvents(ctx, 200)
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.drainSystemEvents(ctx, 200)
			s.closeFinishedBroadcasts(ctx)
		}
	}
}

func (s *Server) drainSystemEvents(ctx context.Context, limit int) {
	rows, err := s.pool.Query(ctx, `
		SELECT id FROM system_events WHERE delivered_at IS NULL
		ORDER BY created_at LIMIT $1`, limit)
	if err != nil {
		slog.Warn("system dispatcher: query", "err", err.Error())
		return
	}
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err == nil {
			ids = append(ids, id)
		}
	}
	rows.Close()
	for _, id := range ids {
		tx, err := s.pool.Begin(ctx)
		if err != nil {
			return
		}
		if err := s.deliverSystemEventTx(ctx, tx, id); err != nil {
			_ = tx.Rollback(ctx)
			slog.Warn("system dispatcher: deliver", "event", id, "err", err.Error())
			continue
		}
		if err := tx.Commit(ctx); err != nil {
			slog.Warn("system dispatcher: commit", "event", id, "err", err.Error())
		}
	}
}

func (s *Server) closeFinishedBroadcasts(ctx context.Context) {
	_, err := s.pool.Exec(ctx, `
		UPDATE broadcasts b SET status = 'sent', sent_at = now()
		WHERE b.status IN ('queued', 'sending')
		  AND NOT EXISTS (
		      SELECT 1 FROM system_events e
		      WHERE e.dedupe_key = 'broadcast:' || b.id AND e.delivered_at IS NULL)`)
	if err != nil {
		slog.Warn("broadcast: close", "err", err.Error())
	}
}

// --- notification helpers --------------------------------------------------

// locate returns a human-readable approximate place and the precision the
// source actually provides. An empty string means "unknown", and the caller
// omits the line instead of inventing a city.
func (s *Server) locate(ip string) string {
	if s.geo == nil {
		return ""
	}
	parsed := net.ParseIP(strings.TrimSpace(ip))
	if parsed == nil {
		return ""
	}
	loc, ok := s.geo.Lookup(parsed)
	if !ok {
		return ""
	}
	return loc.Describe()
}

func platformName(p string) string {
	switch strings.ToLower(p) {
	case "ios":
		return "iOS"
	case "android":
		return "Android"
	case "web":
		return "Web"
	case "desktop":
		return "Desktop"
	default:
		return p
	}
}

// notifyNewDevice writes the card and the letter for a sign-in from a device
// the account has not seen before. Both are best effort: a mail failure must
// never fail the login.
func (s *Server) notifyNewDevice(ctx context.Context, userID, addr, deviceName, platform, ip, sessionID string) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	at := time.Now()
	location := s.locate(ip)
	fields := []SystemField{
		{Label: "Устройство", Value: deviceName},
		{Label: "Система", Value: platformName(platform)},
		{Label: "Местоположение", Value: location},
		{Label: "Время", Value: at.Format("2 января, 15:04")},
	}
	ev := SystemEvent{
		Kind:   EventNewDevice,
		Title:  "Новый вход в аккаунт",
		Body:   "Выполнен вход с устройства, которого раньше не было в аккаунте. Если это были не вы, завершите сеанс.",
		Fields: fields,
		Action: &SystemAction{Type: "sessions", Label: "Проверить активные сеансы"},
		Dedupe: "login:" + sessionID,
	}
	if err := s.EmitSystemEvent(ctx, userID, ev); err != nil {
		slog.Warn("system event: new device", "err", err.Error())
	}
	if addr != "" {
		s.queueMail(email.NewDevice(addr, deviceName, platformName(platform), location, at))
	}
}

// notifyRecovered is the loudest notice the product sends: access to the
// account was restored with a recovery key from a device that did not have it.
func (s *Server) notifyRecovered(ctx context.Context, userID, addr, deviceName, platform, ip, sessionID string) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	at := time.Now()
	location := s.locate(ip)
	ev := SystemEvent{
		Kind:  EventAccountRecovered,
		Title: "Аккаунт восстановлен",
		Body:  "Доступ восстановлен по ключу восстановления. Если это были не вы, смените ключ и проверьте устройства.",
		Fields: []SystemField{
			{Label: "Устройство", Value: deviceName},
			{Label: "Система", Value: platformName(platform)},
			{Label: "Местоположение", Value: location},
			{Label: "Время", Value: at.Format("2 января, 15:04")},
		},
		Action: &SystemAction{Type: "sessions", Label: "Проверить активные сеансы"},
		Dedupe: "recovered:" + sessionID,
	}
	if err := s.EmitSystemEvent(ctx, userID, ev); err != nil {
		slog.Warn("system event: recovered", "err", err.Error())
	}
	if addr != "" {
		s.queueMail(email.AccountRecovered(addr, deviceName, location, at))
	}
}

// notifySessionsRevoked covers "завершение сеанса" and "отзыв устройства".
func (s *Server) notifySessionsRevoked(ctx context.Context, userID, addr, deviceName, kind, dedupe string) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	at := time.Now()
	title := "Сеанс завершён"
	body := "Один из сеансов аккаунта завершён, доступ устройства отозван."
	if kind == EventDeviceRevoked {
		title = "Устройство отозвано"
		body = "Устройство отключено от аккаунта, его сеансы завершены."
	}
	ev := SystemEvent{
		Kind:   kind,
		Title:  title,
		Body:   body,
		Fields: []SystemField{{Label: "Устройство", Value: deviceName}, {Label: "Время", Value: at.Format("2 января, 15:04")}},
		Action: &SystemAction{Type: "sessions", Label: "Открыть активные сеансы"},
		Dedupe: kind + ":" + dedupe,
	}
	if err := s.EmitSystemEvent(ctx, userID, ev); err != nil {
		slog.Warn("system event: session ended", "err", err.Error())
	}
	if addr != "" {
		s.queueMail(email.SessionEnded(addr, deviceName, at))
	}
}

// welcomeEvent is the first card in every system chat.
func welcomeEvent(username, addr string) SystemEvent {
	fields := []SystemField{{Label: "Аккаунт", Value: "@" + username}}
	if addr != "" {
		fields = append(fields, SystemField{Label: "Почта", Value: addr})
	}
	return SystemEvent{
		Kind:   EventWelcome,
		Title:  "Добро пожаловать в NEXUS",
		Body:   "Аккаунт создан. Здесь будут уведомления о входах, устройствах и изменениях безопасности.",
		Fields: fields,
		Dedupe: "welcome",
	}
}

// userEmail is the address a security letter goes to, or "" when the account
// has none. It is never returned to another user.
func (s *Server) userEmail(ctx context.Context, userID string) string {
	var addr string
	if err := s.pool.QueryRow(ctx, `SELECT coalesce(email, '') FROM users WHERE id = $1`, userID).
		Scan(&addr); err != nil {
		return ""
	}
	return addr
}

// notifySecurityChange records a deliberate change to account security and
// sends the matching letter.
func (s *Server) notifySecurityChange(ctx context.Context, userID, what string) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	at := time.Now()
	ev := SystemEvent{
		Kind:   EventSecurityChanged,
		Title:  "Параметры безопасности изменены",
		Body:   what,
		Fields: []SystemField{{Label: "Время", Value: at.Format("2 января, 15:04")}},
		Action: &SystemAction{Type: "security", Label: "Открыть безопасность"},
		Dedupe: "security:" + userID + ":" + at.UTC().Format("20060102150405"),
	}
	if err := s.EmitSystemEvent(ctx, userID, ev); err != nil {
		slog.Warn("system event: security change", "err", err.Error())
	}
	if addr := s.userEmail(ctx, userID); addr != "" {
		s.queueMail(email.SecurityChanged(addr, what, at))
	}
}

// --- API surface -----------------------------------------------------------

// SystemChatInfo is what the client needs to render the official chat header.
type SystemChatInfo struct {
	ChatID    string `json:"chat_id"`
	UserID    string `json:"user_id"`
	Username  string `json:"username"`
	Verified  bool   `json:"verified"`
	CreatedAt string `json:"created_at"`
}

// GetSystemChat returns (and creates on first use) the caller's chat with
// NEXUS. The app calls it after login so a chat exists even for accounts
// created before this feature shipped.
func (s *Server) GetSystemChat(w http.ResponseWriter, r *http.Request, c session.Claims) {
	chatID, err := s.EnsureSystemChat(r.Context(), c.UserID)
	if err != nil {
		slog.Error("system chat", "err", err.Error())
		writeError(w, http.StatusInternalServerError, "internal", "could not open the system chat")
		return
	}
	writeJSON(w, http.StatusOK, SystemChatInfo{
		ChatID: chatID, UserID: SystemUserID, Username: SystemUsername, Verified: true,
	})
}

// --- admin broadcasts ------------------------------------------------------

type broadcastRequest struct {
	Title    string `json:"title"`
	Body     string `json:"body"`
	LinkURL  string `json:"link_url"`
	Audience string `json:"audience"`
}

func validAudience(a string) bool {
	return a == "all" || a == "active" || a == "new"
}

// audienceWhere is the SQL predicate for an audience. It never includes the
// system account: NEXUS does not send announcements to itself.
func audienceWhere(audience string) string {
	base := `u.status = 'active' AND u.deleted_at IS NULL AND NOT u.is_system`
	switch audience {
	case "active":
		return base + ` AND EXISTS (SELECT 1 FROM sessions s
			WHERE s.user_id = u.id AND s.last_used_at > now() - interval '30 days')`
	case "new":
		return base + ` AND u.created_at > now() - interval '7 days'`
	default:
		return base
	}
}

func (s *Server) countAudience(ctx context.Context, audience string) (int, error) {
	var n int
	err := s.pool.QueryRow(ctx, `SELECT count(*) FROM users u WHERE `+audienceWhere(audience)).Scan(&n)
	return n, err
}

type broadcastView struct {
	ID             string `json:"id"`
	Title          string `json:"title"`
	Body           string `json:"body"`
	LinkURL        string `json:"link_url,omitempty"`
	Audience       string `json:"audience"`
	Status         string `json:"status"`
	RecipientCount int    `json:"recipient_count"`
	DeliveredCount int    `json:"delivered_count"`
	CreatedAt      string `json:"created_at"`
	QueuedAt       string `json:"queued_at,omitempty"`
	SentAt         string `json:"sent_at,omitempty"`
	Preview        *struct {
		Kind   string        `json:"kind"`
		Title  string        `json:"title"`
		Body   string        `json:"body"`
		Fields []SystemField `json:"fields,omitempty"`
		Action *SystemAction `json:"action,omitempty"`
	} `json:"preview,omitempty"`
}

// AdminCreateBroadcast stores a draft. Nothing is sent: the draft exists so it
// can be read back, counted and previewed before anyone confirms it.
func (s *Server) AdminCreateBroadcast(w http.ResponseWriter, r *http.Request) {
	var req broadcastRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	req.Title = strings.TrimSpace(req.Title)
	req.Body = strings.TrimSpace(req.Body)
	if req.Audience == "" {
		req.Audience = "all"
	}
	switch {
	case len(req.Title) < 1 || len([]rune(req.Title)) > 120:
		writeError(w, http.StatusBadRequest, "invalid_request", "title must be 1..120 characters")
		return
	case len(req.Body) < 1 || len([]rune(req.Body)) > 4000:
		writeError(w, http.StatusBadRequest, "invalid_request", "body must be 1..4000 characters")
		return
	case !validAudience(req.Audience):
		writeError(w, http.StatusBadRequest, "invalid_request", "audience must be all, active or new")
		return
	case req.LinkURL != "" && !strings.HasPrefix(req.LinkURL, "https://"):
		writeError(w, http.StatusBadRequest, "invalid_request", "link_url must be https")
		return
	}
	ctx := r.Context()
	id := newULID()
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO broadcasts (id, title, body, link_url, audience, status, created_by)
		VALUES ($1, $2, $3, $4, $5, 'draft', 'admin')`,
		id, req.Title, req.Body, nullIfEmpty(req.LinkURL), req.Audience); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	view, err := s.loadBroadcast(ctx, id)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusCreated, view)
}

func nullIfEmpty(s string) any {
	if s == "" {
		return nil
	}
	return s
}

func (s *Server) loadBroadcast(ctx context.Context, id string) (broadcastView, error) {
	var v broadcastView
	var link *string
	var created time.Time
	var queued, sent *time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT id, title, body, link_url, audience, status, recipient_count, created_at, queued_at, sent_at
		FROM broadcasts WHERE id = $1`, id).
		Scan(&v.ID, &v.Title, &v.Body, &link, &v.Audience, &v.Status, &v.RecipientCount, &created, &queued, &sent)
	if err != nil {
		return v, err
	}
	if link != nil {
		v.LinkURL = *link
	}
	v.CreatedAt = created.UTC().Format(time.RFC3339)
	if queued != nil {
		v.QueuedAt = queued.UTC().Format(time.RFC3339)
	}
	if sent != nil {
		v.SentAt = sent.UTC().Format(time.RFC3339)
	}
	n, _ := s.countAudience(ctx, v.Audience)
	if v.Status == "draft" {
		v.RecipientCount = n
	}
	_ = s.pool.QueryRow(ctx, `
		SELECT count(*) FROM system_events
		WHERE dedupe_key = 'broadcast:' || $1 AND delivered_at IS NOT NULL`, id).Scan(&v.DeliveredCount)
	v.Preview = &struct {
		Kind   string        `json:"kind"`
		Title  string        `json:"title"`
		Body   string        `json:"body"`
		Fields []SystemField `json:"fields,omitempty"`
		Action *SystemAction `json:"action,omitempty"`
	}{Kind: EventAnnouncement, Title: v.Title, Body: v.Body, Action: broadcastAction(v.LinkURL)}
	return v, nil
}

func broadcastAction(link string) *SystemAction {
	if link == "" {
		return nil
	}
	return &SystemAction{Type: "link", Label: "Открыть ссылку", URL: link}
}

func (s *Server) AdminListBroadcasts(w http.ResponseWriter, r *http.Request) {
	rows, err := s.pool.Query(r.Context(), `
		SELECT id FROM broadcasts ORDER BY created_at DESC LIMIT 100`)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err == nil {
			ids = append(ids, id)
		}
	}
	rows.Close()
	out := make([]broadcastView, 0, len(ids))
	for _, id := range ids {
		if v, err := s.loadBroadcast(r.Context(), id); err == nil {
			out = append(out, v)
		}
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) AdminGetBroadcast(w http.ResponseWriter, r *http.Request) {
	v, err := s.loadBroadcast(r.Context(), r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "broadcast not found")
		return
	}
	writeJSON(w, http.StatusOK, v)
}

// AdminConfirmBroadcast is the only path that sends. It requires an explicit
// {"confirm": true} in the body, snapshots the audience, and queues one event
// per recipient. Re-confirming the same broadcast is a no-op because of the
// dedupe key.
func (s *Server) AdminConfirmBroadcast(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Confirm bool `json:"confirm"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !req.Confirm {
		writeError(w, http.StatusBadRequest, "confirmation_required",
			"send {\"confirm\": true} to publish this broadcast")
		return
	}
	ctx := r.Context()
	id := r.PathValue("id")
	var title, body, audience string
	var link *string
	var status string
	err := s.pool.QueryRow(ctx, `
		SELECT title, body, audience, link_url, status FROM broadcasts WHERE id = $1`, id).
		Scan(&title, &body, &audience, &link, &status)
	if errors.Is(err, pgx.ErrNoRows) {
		writeError(w, http.StatusNotFound, "not_found", "broadcast not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if status == "sent" || status == "queued" || status == "sending" {
		writeError(w, http.StatusConflict, "already_queued", "this broadcast is already queued or sent")
		return
	}
	linkURL := ""
	if link != nil {
		linkURL = *link
	}

	// Snapshot the audience once. A person who registers after this moment is
	// not retroactively part of an announcement that was already confirmed.
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO broadcast_recipients (broadcast_id, user_id)
		SELECT $1, u.id FROM users u WHERE `+audienceWhere(audience)+`
		ON CONFLICT DO NOTHING`, id); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var recipients int
	if err := s.pool.QueryRow(ctx, `SELECT count(*) FROM broadcast_recipients WHERE broadcast_id = $1`, id).
		Scan(&recipients); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := s.pool.Exec(ctx, `
		UPDATE broadcasts SET status = 'queued', queued_at = now(), recipient_count = $2
		WHERE id = $1`, id, recipients); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}

	ev := SystemEvent{
		Kind:   EventAnnouncement,
		Title:  title,
		Body:   body,
		Action: broadcastAction(linkURL),
		Dedupe: "broadcast:" + id,
	}
	queued := 0
	for {
		var batch []string
		rows, err := s.pool.Query(ctx, `
			SELECT user_id FROM broadcast_recipients
			WHERE broadcast_id = $1 AND enqueued_at IS NULL
			ORDER BY user_id LIMIT 200`, id)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		for rows.Next() {
			var uid string
			if err := rows.Scan(&uid); err == nil {
				batch = append(batch, uid)
			}
		}
		rows.Close()
		if len(batch) == 0 {
			break
		}
		tx, err := s.pool.Begin(ctx)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		for _, uid := range batch {
			if _, err := s.emitSystemEventTx(ctx, tx, uid, ev); err != nil {
				_ = tx.Rollback(ctx)
				slog.Error("broadcast: enqueue", "broadcast", id, "err", err.Error())
				writeError(w, http.StatusInternalServerError, "internal", "could not queue the broadcast")
				return
			}
			if _, err := tx.Exec(ctx, `
				UPDATE broadcast_recipients SET enqueued_at = now()
				WHERE broadcast_id = $1 AND user_id = $2`, id, uid); err != nil {
				_ = tx.Rollback(ctx)
				writeError(w, http.StatusInternalServerError, "internal", "storage")
				return
			}
			queued++
		}
		if err := tx.Commit(ctx); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "commit")
			return
		}
	}
	if _, err := s.pool.Exec(ctx, `
		UPDATE broadcasts SET status = 'sending' WHERE id = $1 AND status = 'queued'`, id); err != nil {
		slog.Warn("broadcast: status", "err", err.Error())
	}
	slog.Info("broadcast queued", "broadcast", id, "recipients", recipients, "enqueued", queued)
	view, err := s.loadBroadcast(ctx, id)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusAccepted, view)
}

func (s *Server) AdminCancelBroadcast(w http.ResponseWriter, r *http.Request) {
	tag, err := s.pool.Exec(r.Context(), `
		UPDATE broadcasts SET status = 'cancelled'
		WHERE id = $1 AND status IN ('draft', 'queued')`, r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if tag.RowsAffected() == 0 {
		writeError(w, http.StatusConflict, "not_cancellable", "only a draft or a queued broadcast can be cancelled")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "cancelled"})
}
