// Command nexus-mvp runs the Stage 4 backend MVP.
package main

import (
	"context"
	"errors"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/nexusgram/nexus/internal/attestation"
	"github.com/nexusgram/nexus/internal/captcha"
	"github.com/nexusgram/nexus/internal/email"
	"github.com/nexusgram/nexus/internal/geoip"
	"github.com/nexusgram/nexus/internal/mvp"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"github.com/nexusgram/nexus/internal/session"
	"github.com/nexusgram/nexus/internal/trust"
)

func main() {
	addr := flag.String("addr", envOr("NEXUS_ADDR", ":8080"), "listen address")
	dsn := flag.String("dsn", envOr("NEXUS_DATABASE_URL", ""), "PostgreSQL DSN")
	blobDir := flag.String("blobs", envOr("NEXUS_BLOB_DIR", "./data/blobs"), "local blob directory")
	flag.Parse()

	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	slog.SetDefault(log)
	if *dsn == "" {
		log.Error("NEXUS_DATABASE_URL is required")
		os.Exit(1)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	cfg, err := pgxpool.ParseConfig(*dsn)
	if err != nil {
		log.Error("dsn", "err", err)
		os.Exit(1)
	}
	cfg.MaxConns = 50
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		log.Error("connect", "err", err)
		os.Exit(1)
	}
	defer pool.Close()

	blobs, err := mvp.NewLocalBlobStore(*blobDir)
	if err != nil {
		log.Error("blob store", "err", err)
		os.Exit(1)
	}

	mailProvider, err := email.New(email.FromEnv())
	if err != nil {
		log.Error("email provider", "err", err)
		os.Exit(1)
	}
	if !email.StatusOf(mailProvider).Configured {
		log.Warn("email delivery is disabled: new registrations will be refused until NEXUS_EMAIL_PROVIDER is configured")
	}

	policy, err := trust.LoadPolicy(envOr("NEXUS_POLICY_FILE", ""))
	if err != nil {
		log.Error("trust policy", "err", err)
		os.Exit(1)
	}
	attestationVerifier, err := attestation.FromEnv()
	if err != nil {
		log.Error("attestation", "err", err)
		os.Exit(1)
	}

	otpPepper := []byte(os.Getenv("NEXUS_OTP_PEPPER"))
	if len(otpPepper) < 16 {
		log.Warn("NEXUS_OTP_PEPPER is missing or short; a random pepper will be used and pending codes will not survive a restart")
		otpPepper = nil
	}

	// Location is optional and never invented: a missing database means the
	// notice simply omits the line. A configured but unreadable file is an
	// operator error worth shouting about, not a reason to stop the API.
	geo, err := geoip.FromEnv()
	if err != nil {
		log.Error("geoip database is unusable, location will be omitted", "err", err.Error())
		geo = geoip.None{}
	}
	if geo.Name() == "none" {
		log.Info("geoip is disabled: sign-in notices will not claim a location")
	}

	sessions := session.New(pool, session.DefaultConfig())
	store := delivery.NewStore(pool)
	engine := delivery.NewEngine(store, log)
	hub := delivery.NewHub(log)
	server := mvp.NewServer(pool, sessions, mvp.Config{
		BlobDir:     *blobDir,
		Email:       mailProvider,
		EmailStatus: email.StatusOf(mailProvider),
		OTPPepper:   otpPepper,
		Policy:      policy,
		AdminToken:  os.Getenv("NEXUS_ADMIN_TOKEN"),
		Captcha:     captcha.FromEnv(),
		Attestation: attestationVerifier,
		GeoIP:       geo,
	}, engine, hub, blobs)

	// The official account is seeded by the migration; this makes the API
	// self-healing if the row is ever missing.
	if err := server.EnsureSystemAccount(ctx); err != nil {
		log.Error("could not ensure the official NEXUS account", "err", err.Error())
	}

	go server.RunMaintenance(ctx)
	go server.RunMailer(ctx)
	// The system dispatcher is the retry path for notices and the delivery
	// path for broadcast fan-out.
	go server.RunSystemDispatcher(ctx)

	// Without a dispatcher the outbox only drains when a device reconnects and
	// replays it, so live WebSocket delivery silently never happens.
	dispatcher := delivery.NewDispatcher(store, hub, log)
	go dispatcher.Run(ctx)

	httpSrv := &http.Server{
		Addr:              *addr,
		Handler:           server.Routes(),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	go func() {
		log.Info("nexus-mvp listening", "addr", *addr)
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error("serve", "err", err)
		}
	}()

	<-ctx.Done()
	shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = httpSrv.Shutdown(shutdown)
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
