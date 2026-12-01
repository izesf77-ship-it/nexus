package mvp

import (
	"net/http"
	"strconv"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

// WS upgrades the connection to the per-device delivery stream.
//
// The access token is deliberately not accepted here: query strings end up in
// proxy logs. The client calls POST /v1/ws-ticket, gets a single-use ticket
// valid for 60 seconds, and passes it as ?ticket=.
func (s *Server) WS(w http.ResponseWriter, r *http.Request) {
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
	since, _ := strconv.ParseInt(r.URL.Query().Get("since_seq"), 10, 64)
	s.hub.ServeWS(w, r, s.delivery, delivery.Claims{
		UserID:   claims.UserID,
		DeviceID: claims.DeviceID,
	}, since)
}
