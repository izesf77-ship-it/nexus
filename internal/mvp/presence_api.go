package mvp

// Presence HTTP surface: reading one user's presence and managing your own
// privacy. The realtime half lives in presence_ws.go; both use decidePresence
// so the socket and the API apply exactly the same rules.

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"time"

	"github.com/nexusgram/nexus/internal/session"
)

// maxPresenceExceptions bounds the per-account exception lists. A presence
// allow/never list longer than this is a scraping pattern, not a social graph,
// and it would make every presence broadcast proportionally expensive.
const maxPresenceExceptions = 500

// presenceResponse is both the REST body and the payload of a realtime
// "presence" frame. Type is only filled for socket frames; REST omits it.
type presenceResponse struct {
	Type           string `json:"type,omitempty"`
	UserID         string `json:"user_id"`
	Status         string `json:"status"`
	LastSeenAt     string `json:"last_seen_at,omitempty"`
	LastSeenCoarse string `json:"last_seen_coarse,omitempty"`
}

func presenceResponseFor(userID string, view presenceView) presenceResponse {
	out := presenceResponse{UserID: userID, Status: view.Status}
	if view.LastSeenAt != nil {
		out.LastSeenAt = view.LastSeenAt.UTC().Format(time.RFC3339)
	}
	out.LastSeenCoarse = view.LastSeenCoarse
	return out
}

type presenceWatcher struct {
	UserID    string
	IsContact bool
	Exception string
}

// presenceTargetState loads the target's privacy setting and the last moment
// the account was reachable. A deleted or suspended account is "not found" for
// presence, like it is for the profile.
func (s *Server) presenceTargetState(ctx context.Context, userID string) (string, *time.Time, error) {
	var privacy string
	var lastSeen *time.Time
	err := s.pool.QueryRow(ctx, `
		SELECT presence_privacy, last_seen_at FROM users
		WHERE id = $1 AND deleted_at IS NULL AND status = 'active'`, userID).
		Scan(&privacy, &lastSeen)
	return privacy, lastSeen, err
}

// effectiveLastSeen merges the persisted value with the in-memory activity
// clock. While an account is online the exact moment moves with every heartbeat
// but is only written to PostgreSQL every presencePersistEvery; the API must
// serve the fresher value.
func (s *Server) effectiveLastSeen(userID string, persisted *time.Time) *time.Time {
	last := persisted
	if active, ok := s.presence.LastActive(userID); ok {
		if last == nil || active.After(*last) {
			last = &active
		}
	}
	return last
}

// persistLastSeen records account-level reachability. Devices have their own
// last_seen_at; this is the value presence exposes.
func (s *Server) persistLastSeen(ctx context.Context, userID string) {
	if _, err := s.pool.Exec(ctx, `
		UPDATE users SET last_seen_at = now() WHERE id = $1 AND deleted_at IS NULL`, userID); err != nil {
		slog.Warn("could not persist presence", "user", userID, "err", err)
	}
}

// persistLastSeenDetached is for paths whose request context is already gone
// (the socket handler is returning after a read error or an idle timeout).
func (s *Server) persistLastSeenDetached(userID string) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	s.persistLastSeen(ctx, userID)
}

// presenceWatchers lists the accounts that share at least one live chat with
// the target, together with the facts needed to filter the target's presence
// for each of them. Blocking in either direction removes the viewer entirely:
// a blocked person should not even learn "offline"/"last seen recently".
func (s *Server) presenceWatchers(ctx context.Context, targetID string) ([]presenceWatcher, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT w.user_id,
		       EXISTS (SELECT 1 FROM contacts c
		               WHERE c.owner_id = $1 AND c.user_id = w.user_id) AS is_contact,
		       coalesce(pe.visibility, '') AS exception
		FROM (
			SELECT cm2.user_id
			FROM chat_members cm1
			JOIN chat_members cm2 ON cm2.chat_id = cm1.chat_id
			WHERE cm1.user_id = $1 AND cm1.left_at IS NULL
			  AND cm2.left_at IS NULL AND cm2.user_id <> $1
		) w
		LEFT JOIN presence_exceptions pe
		       ON pe.owner_id = $1 AND pe.user_id = w.user_id
		WHERE NOT EXISTS (
			SELECT 1 FROM blocks b
			WHERE (b.owner_id = $1 AND b.user_id = w.user_id)
			   OR (b.owner_id = w.user_id AND b.user_id = $1))
		GROUP BY w.user_id, pe.visibility`, targetID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []presenceWatcher{}
	for rows.Next() {
		var w presenceWatcher
		if err := rows.Scan(&w.UserID, &w.IsContact, &w.Exception); err != nil {
			return nil, err
		}
		out = append(out, w)
	}
	return out, rows.Err()
}

// publishPresenceChange broadcasts an online/offline transition to everyone who
// shares a chat with the target and is online themselves. Each recipient gets a
// frame filtered for that recipient; nothing is persisted and nothing is queued
// for offline devices — this is presence, not a message.
func (s *Server) publishPresenceChange(targetID string, online bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	privacy, persisted, err := s.presenceTargetState(ctx, targetID)
	if err != nil {
		if !isNoRows(err) {
			slog.Warn("presence target state", "user", targetID, "err", err)
		}
		return
	}
	watchers, err := s.presenceWatchers(ctx, targetID)
	if err != nil {
		slog.Warn("presence watchers", "user", targetID, "err", err)
		return
	}
	lastSeen := s.effectiveLastSeen(targetID, persisted)
	now := time.Now()
	for _, w := range watchers {
		if !s.presence.IsOnline(w.UserID) {
			continue
		}
		view := decidePresence(presenceVisibilityInput{
			Privacy:   privacy,
			Exception: w.Exception,
			IsContact: w.IsContact,
			Online:    online,
			LastSeen:  lastSeen,
			Now:       now,
		})
		event := presenceResponseFor(targetID, view)
		event.Type = "presence"
		frame, err := json.Marshal(event)
		if err != nil {
			continue
		}
		s.presence.SendToUser(w.UserID, frame)
	}
}

// --- endpoints -------------------------------------------------------------

// GetUserPresence answers GET /v1/users/{id}/presence. The status is computed
// against the target's privacy setting and the requester's relationship to the
// target; the response never contains a field the requester may not see.
func (s *Server) GetUserPresence(w http.ResponseWriter, r *http.Request, c session.Claims) {
	targetID := r.PathValue("id")
	if !isULID(targetID) {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	ctx := r.Context()
	privacy, persisted, err := s.presenceTargetState(ctx, targetID)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "not_found", "user not found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	online := s.presence.IsOnline(targetID)
	input := presenceVisibilityInput{
		Privacy:  privacy,
		IsSelf:   targetID == c.UserID,
		Online:   online,
		LastSeen: s.effectiveLastSeen(targetID, persisted),
		Now:      time.Now(),
	}
	if !input.IsSelf {
		// One round trip for the three relationship facts that decide the
		// view: exception about the requester, contact entry, block in either
		// direction.
		if err := s.pool.QueryRow(ctx, `
			SELECT coalesce((SELECT visibility FROM presence_exceptions
			                 WHERE owner_id = $1 AND user_id = $2), ''),
			       EXISTS (SELECT 1 FROM contacts
			               WHERE owner_id = $1 AND user_id = $2),
			       EXISTS (SELECT 1 FROM blocks
			               WHERE (owner_id = $1 AND user_id = $2)
			                  OR (owner_id = $2 AND user_id = $1))`,
			targetID, c.UserID).Scan(&input.Exception, &input.IsContact, &input.Blocked); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}
	writeJSON(w, http.StatusOK, presenceResponseFor(targetID, decidePresence(input)))
}

// presencePrivacyBody is the settings payload for GET/PUT /v1/privacy/presence.
// allow/never are account ids. "allow" is the same thing as an 'always'
// exception row; the wire keeps both names for readability.
type presencePrivacyBody struct {
	Privacy string   `json:"privacy"`
	Allow   []string `json:"allow"`
	Never   []string `json:"never"`
}

// GetPresencePrivacy answers GET /v1/privacy/presence.
func (s *Server) GetPresencePrivacy(w http.ResponseWriter, r *http.Request, c session.Claims) {
	body, err := s.readPresencePrivacy(r.Context(), c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, body)
}

func (s *Server) readPresencePrivacy(ctx context.Context, ownerID string) (presencePrivacyBody, error) {
	var body presencePrivacyBody
	if err := s.pool.QueryRow(ctx, `
		SELECT presence_privacy FROM users WHERE id = $1`, ownerID).Scan(&body.Privacy); err != nil {
		return body, err
	}
	body.Allow = []string{}
	body.Never = []string{}
	rows, err := s.pool.Query(ctx, `
		SELECT user_id, visibility FROM presence_exceptions
		WHERE owner_id = $1 ORDER BY created_at, user_id`, ownerID)
	if err != nil {
		return body, err
	}
	defer rows.Close()
	for rows.Next() {
		var userID, visibility string
		if err := rows.Scan(&userID, &visibility); err != nil {
			return body, err
		}
		switch visibility {
		case "always":
			body.Allow = append(body.Allow, userID)
		case "never":
			body.Never = append(body.Never, userID)
		}
	}
	return body, rows.Err()
}

// PutPresencePrivacy answers PUT /v1/privacy/presence. The whole setting is
// replaced atomically: privacy value, allow list and never list travel
// together, so a partial failure can never leave half of an allow list active.
func (s *Server) PutPresencePrivacy(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var req presencePrivacyBody
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if !validPresencePrivacy(req.Privacy) {
		writeError(w, http.StatusBadRequest, "invalid_privacy",
			"privacy must be all, contacts or nobody")
		return
	}
	allow, err := normalizePresenceExceptions(req.Allow, c.UserID)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_exception", err.Error())
		return
	}
	never, err := normalizePresenceExceptions(req.Never, c.UserID)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_exception", err.Error())
		return
	}
	if len(allow)+len(never) > maxPresenceExceptions {
		writeError(w, http.StatusBadRequest, "too_many_exceptions",
			"at most 500 presence exceptions are allowed")
		return
	}
	seen := make(map[string]struct{}, len(allow))
	for _, id := range allow {
		seen[id] = struct{}{}
	}
	for _, id := range never {
		if _, both := seen[id]; both {
			writeError(w, http.StatusBadRequest, "invalid_exception",
				"a user cannot be both allowed and hidden")
			return
		}
	}
	all := make([]string, 0, len(allow)+len(never))
	all = append(all, allow...)
	all = append(all, never...)
	ctx := r.Context()
	if len(all) > 0 {
		var found int
		if err := s.pool.QueryRow(ctx, `
			SELECT count(*) FROM users
			WHERE id = ANY($1::text[]) AND deleted_at IS NULL AND status = 'active'`,
			all).Scan(&found); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
		if found != len(all) {
			writeError(w, http.StatusBadRequest, "unknown_user",
				"allow/never contain an account that does not exist")
			return
		}
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, `
		UPDATE users SET presence_privacy = $2 WHERE id = $1`, c.UserID, req.Privacy); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if _, err := tx.Exec(ctx, `
		DELETE FROM presence_exceptions WHERE owner_id = $1`, c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	if len(allow) > 0 {
		if _, err := tx.Exec(ctx, `
			INSERT INTO presence_exceptions (owner_id, user_id, visibility)
			SELECT $1, unnest($2::text[]), 'always'`, c.UserID, allow); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}
	if len(never) > 0 {
		if _, err := tx.Exec(ctx, `
			INSERT INTO presence_exceptions (owner_id, user_id, visibility)
			SELECT $1, unnest($2::text[]), 'never'`, c.UserID, never); err != nil {
			writeError(w, http.StatusInternalServerError, "internal", "storage")
			return
		}
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	body, err := s.readPresencePrivacy(ctx, c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, body)
}

func validPresencePrivacy(v string) bool {
	switch v {
	case "all", "contacts", "nobody":
		return true
	}
	return false
}

// normalizePresenceExceptions validates, de-duplicates and self-check a list of
// account ids from a settings update.
func normalizePresenceExceptions(ids []string, selfID string) ([]string, error) {
	out := make([]string, 0, len(ids))
	seen := make(map[string]struct{}, len(ids))
	for _, id := range ids {
		if !isULID(id) {
			return nil, errInvalidPresenceID(id)
		}
		if id == selfID {
			return nil, errInvalidPresenceTarget()
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}

type presenceValidationError string

func (e presenceValidationError) Error() string { return string(e) }

func errInvalidPresenceID(id string) error {
	return presenceValidationError("not a valid account id: " + id)
}

func errInvalidPresenceTarget() error {
	return presenceValidationError("cannot add yourself to a presence exception")
}
