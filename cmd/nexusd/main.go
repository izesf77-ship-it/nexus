// Command nexusd is the Stage-1 skeleton, not the product server.
//
// It serves /healthz, /readyz, /version and /v1/config and nothing else. The
// API — accounts, auth, devices, chats, MLS envelopes, WebSocket — lives in
// cmd/nexus-mvp. Deploying this binary makes every /v1 call return 404, which
// is exactly how the first Docker image shipped, so the Dockerfile and
// compose.dev.yml now build nexus-mvp.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/nexusgram/nexus/internal/platform/config"
	"github.com/nexusgram/nexus/internal/platform/httpserver"
	"github.com/nexusgram/nexus/internal/platform/version"
)

func main() {
	if err := run(); err != nil {
		slog.Error("fatal", "err", err)
		os.Exit(1)
	}
}

func run() error {
	var configPath string
	flag.StringVar(&configPath, "config", "", "path to config file (optional; env takes precedence)")
	flag.Parse()

	cfg, err := config.Load(configPath)
	if err != nil {
		return fmt.Errorf("load config: %w", err)
	}

	level := slog.LevelInfo
	if cfg.Debug {
		level = slog.LevelDebug
	}
	logger := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: level}))
	slog.SetDefault(logger)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	// The pool is optional at boot so the process can serve /healthz while the
	// database is being restored; /readyz reports the real state.
	var pool *pgxpool.Pool
	if cfg.DatabaseURL != "" {
		poolCfg, err := pgxpool.ParseConfig(cfg.DatabaseURL)
		if err != nil {
			return fmt.Errorf("parse database url: %w", err)
		}
		poolCfg.MaxConns = int32(cfg.DatabaseMaxConns)
		poolCfg.MaxConnLifetime = 30 * time.Minute
		poolCfg.MaxConnIdleTime = 5 * time.Minute
		p, err := pgxpool.NewWithConfig(ctx, poolCfg)
		if err != nil {
			return fmt.Errorf("create pool: %w", err)
		}
		pool = p
		defer pool.Close()
	}

	srv := httpserver.New(httpserver.Options{
		Addr:    cfg.HTTPAddr,
		Env:     cfg.Env,
		Version: version.String(),
		Pool:    pool,
		Logger:  logger,
	})

	errCh := make(chan error, 1)
	go func() {
		logger.Info("listening", "addr", cfg.HTTPAddr, "env", cfg.Env, "version", version.String())
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
		logger.Info("shutdown requested")
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("shutdown: %w", err)
	}
	logger.Info("stopped")
	return nil
}
