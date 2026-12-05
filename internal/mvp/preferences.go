package mvp

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"

	"github.com/nexusgram/nexus/internal/session"
)

// Appearance is the one piece of client state that should follow a person
// between devices: the theme they picked. It is stored as an opaque JSON
// object. The server never interprets colours or radii — it only enforces a
// size limit and the shape of the envelope, so a new client theme format does
// not need a migration and a malicious payload cannot become executable.
const maxAppearanceBytes = 16 << 10

type appearanceEnvelope struct {
	Appearance json.RawMessage `json:"appearance"`
}

func (s *Server) GetAppearance(w http.ResponseWriter, r *http.Request, c session.Claims) {
	var raw []byte
	err := s.pool.QueryRow(r.Context(),
		`SELECT appearance FROM user_preferences WHERE user_id = $1`,
		c.UserID).Scan(&raw)
	if isNoRows(err) {
		writeJSON(w, http.StatusOK, appearanceEnvelope{Appearance: json.RawMessage("null")})
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not load appearance")
		return
	}
	writeJSON(w, http.StatusOK, appearanceEnvelope{Appearance: json.RawMessage(raw)})
}

func (s *Server) PutAppearance(w http.ResponseWriter, r *http.Request, c session.Claims) {
	body, err := io.ReadAll(io.LimitReader(r.Body, maxAppearanceBytes+1))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "could not read body")
		return
	}
	if len(body) > maxAppearanceBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "too_large",
			"appearance payload exceeds 16 KiB")
		return
	}

	var envelope appearanceEnvelope
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&envelope); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request",
			`expected {"appearance": {...}}`)
		return
	}
	if err := validateAppearance(envelope.Appearance); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}

	_, err = s.pool.Exec(r.Context(), `
		INSERT INTO user_preferences (user_id, appearance, updated_at)
		VALUES ($1, $2, now())
		ON CONFLICT (user_id) DO UPDATE
		SET appearance = EXCLUDED.appearance, updated_at = now()`,
		c.UserID, []byte(envelope.Appearance))
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not save appearance")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

// validateAppearance rejects anything that is not a small, flat-ish JSON
// object. Arrays and scalars are not preferences; an empty object means the
// client sent nothing useful.
func validateAppearance(raw json.RawMessage) error {
	if len(raw) == 0 || string(raw) == "null" {
		return errors.New("appearance is required")
	}
	var probe map[string]json.RawMessage
	if err := json.Unmarshal(raw, &probe); err != nil {
		return errors.New("appearance must be a JSON object")
	}
	if len(probe) == 0 {
		return errors.New("appearance must not be empty")
	}
	if len(probe) > 16 {
		return errors.New("appearance has too many fields")
	}
	return nil
}
