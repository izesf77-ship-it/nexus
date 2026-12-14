package mvp

import (
	"net/http"
	"testing"

	"github.com/nexusgram/nexus/internal/platform/version"
)

// Production smoke tests need /readyz to reflect real database connectivity
// and /version to prove which build is running. /healthz stays a liveness-only
// probe; these tests pin the contract without exposing any dependency detail.
func TestReadyzAndVersion(t *testing.T) {
	e := newEnv(t)

	var ready struct {
		Status   string `json:"status"`
		Database string `json:"database"`
		Code     string `json:"code"`
	}
	e.do(http.MethodGet, "/readyz", "", "", nil, http.StatusOK, &ready)
	if ready.Status != "ready" || ready.Database != "ok" {
		t.Fatalf("readyz = %+v, want status=ready database=ok", ready)
	}
	if ready.Code != "" {
		t.Fatalf("readyz code = %q on success, want empty", ready.Code)
	}

	var versionBody map[string]any
	e.do(http.MethodGet, "/version", "", "", nil, http.StatusOK, &versionBody)
	got, _ := versionBody["version"].(string)
	if got == "" {
		t.Fatalf("version body = %v, want non-empty version", versionBody)
	}
	if got != version.String() {
		t.Fatalf("version = %q, want %q", got, version.String())
	}
	if len(versionBody) != 1 {
		t.Fatalf("version body = %v, want only the version field", versionBody)
	}

	// The existing liveness endpoint must not change shape.
	var health map[string]string
	e.do(http.MethodGet, "/healthz", "", "", nil, http.StatusOK, &health)
	if health["status"] != "ok" {
		t.Fatalf("healthz = %v, want status ok", health)
	}
}

func TestReadyzWithoutDatabase(t *testing.T) {
	e := newEnv(t)
	e.srv.pool = nil

	var ready struct {
		Status   string `json:"status"`
		Database string `json:"database"`
		Code     string `json:"code"`
	}
	e.do(http.MethodGet, "/readyz", "", "", nil, http.StatusServiceUnavailable, &ready)
	if ready.Status != "not_ready" || ready.Database != "not_configured" || ready.Code != "database_not_configured" {
		t.Fatalf("readyz without pool = %+v, want not_ready/not_configured/database_not_configured", ready)
	}
}

func TestReadyzUnreachableDatabase(t *testing.T) {
	e := newEnv(t)
	// Closing the pool makes Ping fail immediately, which is the same branch a
	// restarted or network-partitioned PostgreSQL takes in production.
	e.pool.Close()

	var ready struct {
		Status   string `json:"status"`
		Database string `json:"database"`
		Code     string `json:"code"`
		Detail   string `json:"detail"`
	}
	e.do(http.MethodGet, "/readyz", "", "", nil, http.StatusServiceUnavailable, &ready)
	if ready.Status != "not_ready" || ready.Database != "unreachable" || ready.Code != "database_unavailable" {
		t.Fatalf("readyz with closed pool = %+v, want not_ready/unreachable/database_unavailable", ready)
	}
	// The driver error must not leak through the body.
	if ready.Detail != "" {
		t.Fatalf("readyz leaked detail %q", ready.Detail)
	}
}
