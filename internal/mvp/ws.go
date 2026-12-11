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

	// A live authenticated delivery socket proves the account is reachable, so
	// it participates in presence. Unlike /v1/ws/presence this socket has no
	// application-level heartbeat (its wire protocol is sequenced events only),
	// so the only transition it can report is connect and disconnect; accurate
	// heartbeat/timeout presence comes from the realtime socket, which is why
	// both share one PresenceHub.
	pc, becameOnline := s.presence.Add(claims.UserID, claims.DeviceID, nil)
	s.presence.Touch(claims.UserID)
	s.persistLastSeen(r.Context(), claims.UserID)
	if becameOnline {
		s.publishPresenceChange(claims.UserID, true)
	}
	defer func() {
		pc.close()
		if s.presence.Remove(pc) {
			s.persistLastSeenDetached(claims.UserID)
			s.publishPresenceChange(claims.UserID, false)
		}
	}()

	since, _ := strconv.ParseInt(r.URL.Query().Get("since_seq"), 10, 64)
	s.hub.ServeWS(w, r, s.delivery, delivery.Claims{
		UserID:   claims.UserID,
		DeviceID: claims.DeviceID,
	}, since)
}
