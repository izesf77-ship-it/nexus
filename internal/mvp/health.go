package mvp

import (
	"context"
	"log/slog"
	"net/http"
	"time"

	"github.com/nexusgram/nexus/internal/platform/version"
)

// readyPingTimeout bounds one readiness probe. A probe must never hang on a
// half-open database socket: the orchestrator asks again a moment later.
const readyPingTimeout = 2 * time.Second

// Readyz reports whether this process can serve traffic. The only dependency
// that can make the API unready at runtime is PostgreSQL; a live process with
// an unreachable database is not useful. The response deliberately contains a
// stable status/database/code triple and never the underlying driver error,
// which can name hosts or users.
func (s *Server) Readyz(w http.ResponseWriter, r *http.Request) {
	if s.pool == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{
			"status":   "not_ready",
			"database": "not_configured",
			"code":     "database_not_configured",
		})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), readyPingTimeout)
	defer cancel()
	if err := s.pool.Ping(ctx); err != nil {
		slog.Warn("readiness check failed", "reason", "database_unavailable")
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{
			"status":   "not_ready",
			"database": "unreachable",
			"code":     "database_unavailable",
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{
		"status":   "ready",
		"database": "ok",
	})
}

// Version returns the build version baked into the binary. The Dockerfile
// injects it through -ldflags from the VERSION build argument, so deploying
// with VERSION=<commit SHA> makes /version prove which commit is running.
func (s *Server) Version(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"version": version.String()})
}
