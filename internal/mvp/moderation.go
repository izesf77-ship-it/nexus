package mvp

import (
	"crypto/subtle"
	"net/http"
	"strings"
	"time"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

// Moderation keeps the server blind to message content. A report points at a
// message id; the reviewer sees who sent it, when, and what the reporter chose
// to write. The ciphertext is never selected by any query in this file, so
// there is nothing to leak and nothing to subpoena that the server could read.

var reportCategories = map[string]string{
	"spam":          "spam",
	"abuse":         "abuse",
	"impersonation": "impersonation",
	"scam":          "scam",
	"other":         "other",
}

type reportRequest struct {
	TargetUserID string `json:"target_user_id"`
	MessageID    string `json:"message_id"`
	ChatID       string `json:"chat_id"`
	Category     string `json:"category"`
	Note         string `json:"note"`
}

func (s *Server) CreateReport(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req reportRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	category, ok := reportCategories[req.Category]
	if !ok {
		writeError(w, http.StatusBadRequest, "invalid_category", "unknown report category")
		return
	}
	if len(req.Note) > 1000 {
		writeError(w, http.StatusBadRequest, "invalid_request", "note is too long")
		return
	}
	ctx := r.Context()
	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	if st.Level == trust.LevelBlocked {
		writeError(w, http.StatusForbidden, "account_blocked", "this account cannot send reports")
		return
	}
	if dec, err := s.abuse.Consume(ctx, abuse.User(c.UserID),
		abuse.Rule{Name: "report:day", Window: 24 * time.Hour, Limit: st.Limits.ReportsPerDay}); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	} else if !dec.Allowed {
		writeLimit(w, dec, "too many reports today")
		return
	}

	target := req.TargetUserID
	chatID := req.ChatID
	if req.MessageID != "" {
		var sender, msgChat string
		if err := s.pool.QueryRow(ctx, `
			SELECT sender_id, chat_id FROM messages WHERE id = $1`, req.MessageID).
			Scan(&sender, &msgChat); err != nil {
			writeError(w, http.StatusNotFound, "not_found", "message not found")
			return
		}
		if _, err := s.membership(r, msgChat, c.UserID); err != nil {
			writeError(w, http.StatusForbidden, "forbidden", "not a member of this chat")
			return
		}
		if sender == c.UserID {
			writeError(w, http.StatusBadRequest, "invalid_request", "cannot report your own message")
			return
		}
		target, chatID = sender, msgChat
	}
	if target == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "target_user_id or message_id is required")
		return
	}
	if target == c.UserID {
		writeError(w, http.StatusBadRequest, "invalid_request", "cannot report yourself")
		return
	}
	if _, err := s.loadUser(ctx, target); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}

	id := newULID()
	var msgID any
	if req.MessageID != "" {
		msgID = req.MessageID
	}
	var chat any
	if chatID != "" {
		chat = chatID
	}
	_, err = s.pool.Exec(ctx, `
		INSERT INTO reports (id, reporter_id, target_user_id, target_message_id, chat_id, category, note)
		VALUES ($1, $2, $3, $4, $5, $6, nullif($7, ''))`,
		id, c.UserID, target, msgID, chat, category, req.Note)
	if err != nil {
		if uniqueConstraint(err) == "reports_once_per_message_idx" {
			writeJSON(w, http.StatusOK, map[string]string{"status": "already_reported"})
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "could not store report")
		return
	}
	s.sessions.Event(ctx, target, "", "report_received", "info")
	writeJSON(w, http.StatusCreated, map[string]string{"report_id": id, "status": "open"})
}

// MyRestrictions is the transparent half of the trust engine: what level
// applies, why, which limits that means, and which action can be appealed.
func (s *Server) MyRestrictions(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ctx := r.Context()
	st, err := s.trust.For(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "trust")
		return
	}
	out := map[string]any{
		"level":       st.Level,
		"reason":      st.Reason,
		"reason_code": st.ReasonCode,
		"limits":      st.Limits,
		"appealable":  st.Appealable,
	}
	if st.RestrictedUntil != nil {
		out["restricted_until"] = st.RestrictedUntil.UTC().Format(time.RFC3339)
	}
	if action, err := s.trust.ActiveRestriction(ctx, c.UserID); err == nil && action != nil {
		out["action"] = action
	}
	var appealID, status string
	var createdAt time.Time
	if err := s.pool.QueryRow(ctx, `
		SELECT id, status, created_at FROM appeals
		WHERE user_id = $1 AND status = 'open' ORDER BY created_at DESC LIMIT 1`,
		c.UserID).Scan(&appealID, &status, &createdAt); err == nil {
		out["appeal"] = map[string]any{
			"id": appealID, "status": status,
			"created_at": createdAt.UTC().Format(time.RFC3339),
		}
	}
	writeJSON(w, http.StatusOK, out)
}

type appealRequest struct {
	ActionID string `json:"action_id"`
	Text     string `json:"text"`
}

func (s *Server) CreateAppeal(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req appealRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	text := strings.TrimSpace(req.Text)
	if len(text) < 1 || len(text) > 2000 {
		writeError(w, http.StatusBadRequest, "invalid_request", "text must be 1..2000 characters")
		return
	}
	ctx := r.Context()
	actionID := req.ActionID
	if actionID == "" {
		if action, err := s.trust.ActiveRestriction(ctx, c.UserID); err == nil && action != nil {
			actionID = action.ID
		}
	}
	if actionID != "" {
		var owner string
		if err := s.pool.QueryRow(ctx, `
			SELECT user_id FROM moderation_actions WHERE id = $1 AND revoked_at IS NULL`,
			actionID).Scan(&owner); err != nil || owner != c.UserID {
			writeError(w, http.StatusNotFound, "not_found", "action not found")
			return
		}
	}
	id := newULID()
	var action any
	if actionID != "" {
		action = actionID
	}
	if _, err := s.pool.Exec(ctx, `
		INSERT INTO appeals (id, user_id, action_id, text) VALUES ($1, $2, $3, $4)`,
		id, c.UserID, action, text); err != nil {
		if uniqueConstraint(err) == "appeals_open_idx" {
			writeError(w, http.StatusConflict, "appeal_exists", "an appeal is already open")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal", "could not store appeal")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]string{"appeal_id": id, "status": "open"})
}

// --- admin -----------------------------------------------------------------

func (s *Server) admin(next func(http.ResponseWriter, *http.Request)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if s.adminToken == "" {
			// No admin surface rather than an open one.
			http.NotFound(w, r)
			return
		}
		got := r.Header.Get("X-Admin-Token")
		if subtle.ConstantTimeCompare([]byte(got), []byte(s.adminToken)) != 1 {
			writeError(w, http.StatusUnauthorized, "unauthorized", "admin token is required")
			return
		}
		next(w, r)
	}
}

func (s *Server) AdminListReports(w http.ResponseWriter, r *http.Request) {
	status := r.URL.Query().Get("status")
	if status == "" {
		status = "open"
	}
	rows, err := s.pool.Query(r.Context(), `
		SELECT r.id, r.reporter_id, coalesce(ru.username, ''), r.target_user_id,
		       coalesce(tu.username, ''), coalesce(r.target_message_id, ''), r.category,
		       coalesce(r.note, ''), r.status, r.created_at
		FROM reports r
		LEFT JOIN users ru ON ru.id = r.reporter_id
		LEFT JOIN users tu ON tu.id = r.target_user_id
		WHERE r.status = $1 ORDER BY r.created_at LIMIT 200`, status)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	out := []map[string]any{}
	for rows.Next() {
		var id, reporterID, reporterName, targetID, targetName, messageID, category, note, st string
		var created time.Time
		if err := rows.Scan(&id, &reporterID, &reporterName, &targetID, &targetName,
			&messageID, &category, &note, &st, &created); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		out = append(out, map[string]any{
			"id": id, "reporter_id": reporterID, "reporter": reporterName,
			"target_user_id": targetID, "target": targetName,
			"message_id": messageID, "category": category, "note": note,
			"status": st, "created_at": created.UTC().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, out)
}

type resolveReportRequest struct {
	Status        string `json:"status"`
	Note          string `json:"note"`
	Action        string `json:"action"`
	DurationHours int    `json:"duration_hours"`
}

func (s *Server) AdminResolveReport(w http.ResponseWriter, r *http.Request) {
	var req resolveReportRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Status != "upheld" && req.Status != "dismissed" {
		writeError(w, http.StatusBadRequest, "invalid_request", "status must be upheld or dismissed")
		return
	}
	if req.Action != "" && req.Action != "warn" && req.Action != "restrict" && req.Action != "block" {
		writeError(w, http.StatusBadRequest, "invalid_request", "unknown action")
		return
	}
	ctx := r.Context()
	var target, category string
	var current string
	if err := s.pool.QueryRow(ctx, `
		SELECT coalesce(target_user_id, ''), category, status FROM reports WHERE id = $1`,
		r.PathValue("id")).Scan(&target, &category, &current); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "report not found")
		return
	}
	if current != "open" {
		writeError(w, http.StatusConflict, "already_resolved", "report is already resolved")
		return
	}
	if req.Status == "upheld" && target != "" && req.Action != "" {
		var until *time.Time
		if req.DurationHours > 0 {
			t := time.Now().Add(time.Duration(req.DurationHours) * time.Hour)
			until = &t
		}
		if _, err := s.trust.ApplyAction(ctx, target, req.Action, "report:"+category,
			req.Note, "admin", until, r.PathValue("id")); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "could not apply action")
			return
		}
	}
	if _, err := s.pool.Exec(ctx, `
		UPDATE reports SET status = $1, reviewed_at = now(), reviewer = 'admin',
		       resolution_note = nullif($2, '')
		WHERE id = $3`, req.Status, req.Note, r.PathValue("id")); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": req.Status})
}

func (s *Server) AdminListAppeals(w http.ResponseWriter, r *http.Request) {
	status := r.URL.Query().Get("status")
	if status == "" {
		status = "open"
	}
	rows, err := s.pool.Query(r.Context(), `
		SELECT a.id, a.user_id, coalesce(u.username, ''), coalesce(a.action_id, ''),
		       a.text, a.status, a.created_at
		FROM appeals a LEFT JOIN users u ON u.id = a.user_id
		WHERE a.status = $1 ORDER BY a.created_at LIMIT 200`, status)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	out := []map[string]any{}
	for rows.Next() {
		var id, userID, username, actionID, text, st string
		var created time.Time
		if err := rows.Scan(&id, &userID, &username, &actionID, &text, &st, &created); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		out = append(out, map[string]any{
			"id": id, "user_id": userID, "username": username, "action_id": actionID,
			"text": text, "status": st, "created_at": created.UTC().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, out)
}

type resolveAppealRequest struct {
	Status     string `json:"status"`
	Resolution string `json:"resolution"`
}

func (s *Server) AdminResolveAppeal(w http.ResponseWriter, r *http.Request) {
	var req resolveAppealRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if req.Status != "accepted" && req.Status != "rejected" {
		writeError(w, http.StatusBadRequest, "invalid_request", "status must be accepted or rejected")
		return
	}
	ctx := r.Context()
	var userID, actionID, current string
	if err := s.pool.QueryRow(ctx, `
		SELECT user_id, coalesce(action_id, ''), status FROM appeals WHERE id = $1`,
		r.PathValue("id")).Scan(&userID, &actionID, &current); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "appeal not found")
		return
	}
	if current != "open" {
		writeError(w, http.StatusConflict, "already_resolved", "appeal is already resolved")
		return
	}
	if req.Status == "accepted" {
		if actionID != "" {
			if err := s.trust.RevokeAction(ctx, actionID, req.Resolution); err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "could not revoke action")
				return
			}
		} else {
			// An automatic restriction has no action row; clearing the manual
			// level and recomputing is the equivalent.
			if _, err := s.trust.ApplyAction(ctx, userID, "clear", "appeal_accepted",
				req.Resolution, "admin", nil, ""); err != nil {
				writeError(w, http.StatusInternalServerError, "internal", "could not clear restriction")
				return
			}
			// Without an action row the restriction was automatic; forgiving
			// the reports behind it is what actually lifts it.
			_ = s.trust.SetSignals(ctx, userID, map[string]any{
				"appeal_granted_at": time.Now().UTC().Format(time.RFC3339),
			})
		}
	}
	if _, err := s.pool.Exec(ctx, `
		UPDATE appeals SET status = $1, resolved_at = now(), resolution = nullif($2, '')
		WHERE id = $3`, req.Status, req.Resolution, r.PathValue("id")); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": req.Status})
}

type adminActionRequest struct {
	Action        string `json:"action"`
	ReasonCode    string `json:"reason_code"`
	Note          string `json:"note"`
	DurationHours int    `json:"duration_hours"`
}

func (s *Server) AdminUserAction(w http.ResponseWriter, r *http.Request) {
	var req adminActionRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	switch req.Action {
	case "warn", "restrict", "block", "unblock", "clear":
	default:
		writeError(w, http.StatusBadRequest, "invalid_request", "unknown action")
		return
	}
	if req.ReasonCode == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "reason_code is required")
		return
	}
	var until *time.Time
	if req.DurationHours > 0 {
		t := time.Now().Add(time.Duration(req.DurationHours) * time.Hour)
		until = &t
	}
	action, err := s.trust.ApplyAction(r.Context(), r.PathValue("id"), req.Action,
		req.ReasonCode, req.Note, "admin", until, "")
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not apply action")
		return
	}
	writeJSON(w, http.StatusOK, action)
}

func (s *Server) AdminUserActions(w http.ResponseWriter, r *http.Request) {
	rows, err := s.pool.Query(r.Context(), `
		SELECT id, action, reason_code, coalesce(note, ''), actor, starts_at, ends_at, created_at, revoked_at
		FROM moderation_actions WHERE user_id = $1 ORDER BY created_at DESC LIMIT 100`,
		r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer rows.Close()
	out := []trust.Action{}
	for rows.Next() {
		var a trust.Action
		var note string
		var ends, revoked *time.Time
		if err := rows.Scan(&a.ID, &a.Action, &a.Reason, &note, &a.Actor,
			&a.StartsAt, &ends, &a.CreatedAt, &revoked); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		a.UserID = r.PathValue("id")
		a.Note = note
		a.EndsAt = ends
		a.RevokedAt = revoked
		out = append(out, a)
	}
	writeJSON(w, http.StatusOK, out)
}
