// Command poc-delivery runs the Stage 2 message delivery proof of concept.
//
// It is intentionally separate from cmd/nexusd: the POC exercises the delivery
// engine (idempotency, transactional outbox, per-device seq, WS ack, sync) on
// the Stage 1 schema without changing the production binary.
package main

import (
	"context"
	"errors"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

func main() {
	var (
		addr   = flag.String("addr", envOr("NEXUS_POC_ADDR", ":8090"), "HTTP listen address")
		dsn    = flag.String("dsn", envOr("NEXUS_DATABASE_URL", ""), "PostgreSQL DSN")
		secret = flag.String("secret", envOr("NEXUS_POC_SECRET", "poc-dev-secret-change-me"), "HMAC token secret")
		dev    = flag.Bool("dev", envOr("NEXUS_POC_DEV", "1") == "1", "enable the dev seed endpoint")
		tickMS = flag.Int("dispatch-ms", envInt("NEXUS_POC_DISPATCH_MS", 50), "outbox dispatcher tick in milliseconds")
	)
	flag.Parse()

	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	slog.SetDefault(log)

	if *dsn == "" {
		log.Error("NEXUS_DATABASE_URL is required")
		os.Exit(1)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	poolCfg, err := pgxpool.ParseConfig(*dsn)
	if err != nil {
		log.Error("parse dsn", "err", err)
		os.Exit(1)
	}
	poolCfg.MaxConns = 50
	pool, err := pgxpool.NewWithConfig(ctx, poolCfg)
	if err != nil {
		log.Error("connect", "err", err)
		os.Exit(1)
	}
	defer pool.Close()

	if err := pool.Ping(ctx); err != nil {
		log.Error("ping", "err", err)
		os.Exit(1)
	}

	store := delivery.NewStore(pool)
	engine := delivery.NewEngine(store, log)
	hub := delivery.NewHub(log)
	dispatcher := delivery.NewDispatcher(store, hub, log).
		WithInterval(time.Duration(*tickMS) * time.Millisecond)
	go dispatcher.Run(ctx)

	maintenance := delivery.NewMaintenance(store, delivery.DefaultMaintenanceConfig(), log)
	go maintenance.Run(ctx, 15*time.Minute)

	api := delivery.NewAPI(engine, hub, []byte(*secret), *dev, log).
		WithDispatcher(dispatcher).
		WithMaintenance(maintenance)
	srv := &http.Server{
		Addr:              *addr,
		Handler:           api.Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	go func() {
		log.Info("poc-delivery listening", "addr", *addr, "dispatch_ms", *tickMS)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error("serve", "err", err)
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutdownCtx)
	log.Info("stopped")
}

func envOr(key, fallback string) string {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		return v
	}
	return fallback
}

func envInt(key string, fallback int) int {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return fallback
}
