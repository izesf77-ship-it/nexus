package config

import "testing"

func TestLoadDefaults(t *testing.T) {
	cfg, err := Load("")
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.Env != "development" {
		t.Errorf("Env = %q, want development", cfg.Env)
	}
	if cfg.HTTPAddr != ":8080" {
		t.Errorf("HTTPAddr = %q, want :8080", cfg.HTTPAddr)
	}
	if cfg.DatabaseMaxConns != 25 {
		t.Errorf("DatabaseMaxConns = %d, want 25", cfg.DatabaseMaxConns)
	}
}

func TestLoadEnvOverrides(t *testing.T) {
	t.Setenv("NEXUS_ENV", "production")
	t.Setenv("NEXUS_HTTP_ADDR", "127.0.0.1:9090")
	t.Setenv("NEXUS_DATABASE_MAX_CONNS", "7")
	t.Setenv("NEXUS_DEBUG", "true")

	cfg, err := Load("")
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.Env != "production" || cfg.HTTPAddr != "127.0.0.1:9090" || cfg.DatabaseMaxConns != 7 || !cfg.Debug {
		t.Fatalf("unexpected config: %+v", cfg)
	}
}

func TestLoadRejectsInvalidPoolSize(t *testing.T) {
	t.Setenv("NEXUS_DATABASE_MAX_CONNS", "0")
	if _, err := Load(""); err == nil {
		t.Fatal("expected error for zero pool size")
	}
}
