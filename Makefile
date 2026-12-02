# NEXUS — build and development tasks.
# Toolchain: Go 1.26.11 (see go.mod). No Makefile features beyond POSIX make.

# Local settings, when present, are exported to every recipe: without this
# `make migrate-up` runs with an empty DSN and fails with a confusing parse
# error instead of "copy .env.example to .env".
-include .env
export

BINARY      := nexusd
API_BINARY  := nexus-mvp
GO          ?= go
VERSION     ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS     := -s -w -X github.com/nexusgram/nexus/internal/platform/version.version=$(VERSION)

.PHONY: all build build-api run run-skeleton test test-race test-e2e ios-config lint vet fmt tidy clean migrate-up migrate-down docker-build docker-up docker-down

all: build build-api

# Stage-1 skeleton: health, readiness, version, client config only.
build:
	$(GO) build -trimpath -ldflags "$(LDFLAGS)" -o bin/$(BINARY) ./cmd/nexusd

# The API server: accounts, auth, devices, chats, MLS envelopes, WebSocket.
build-api:
	$(GO) build -trimpath -ldflags "$(LDFLAGS)" -o bin/$(API_BINARY) ./cmd/nexus-mvp

# `make run` starts the API, because that is the server people mean. The
# skeleton is still reachable as `make run-skeleton`.
run: run-api

run-api:
	$(GO) run ./cmd/nexus-mvp

run-skeleton:
	$(GO) run ./cmd/nexusd

# Every package truncates the same test database in newEnv(), so packages must
# not run concurrently: `-p 1` is a correctness requirement, not a speed
# trade-off. Without it the suite fails intermittently for no real reason.
test:
	$(GO) test -p 1 ./... -count=1

test-race:
	$(GO) test -race -p 1 ./... -count=1

# End-to-end: Go server + PostgreSQL + WebSocket + real MLS in a separate
# process. Needs NEXUS_TEST_DATABASE_URL and a migrated database.
test-e2e:
	cargo build -p nexus-crypto --bin nexus-crypto-cli
	NEXUS_CRYPTO_CLI="$(CURDIR)/target/debug/nexus-crypto-cli" \
		$(GO) test ./internal/poc/delivery -run TestE2E -count=1 -v

# Writes ios/Generated/{BuildConfig.xcconfig,BuildStamp.swift,build-info.env}
# from ios/VERSION and the current commit. Required before `xcodegen generate`
# and before opening the project in Xcode.
ios-config:
	./ios/scripts/generate-build-config.sh

vet:
	$(GO) vet ./...

lint: vet
	@command -v golangci-lint >/dev/null 2>&1 && golangci-lint run ./... || echo "golangci-lint not installed, skipped"

fmt:
	gofmt -l -w .

tidy:
	$(GO) mod tidy

clean:
	rm -rf bin

# Requires goose: go install github.com/pressly/goose/v3/cmd/goose@latest
migrate-up:
	goose -dir migrations postgres "$$NEXUS_DATABASE_URL" up

migrate-down:
	goose -dir migrations postgres "$$NEXUS_DATABASE_URL" down

docker-build:
	docker build -f deploy/docker/Dockerfile -t nexus-mvp:$(VERSION) .

# Postgres + migrations + API in the right order. Registration works as soon as
# the api container is up; no goose install on the host is needed.
docker-up:
	docker compose -f deploy/docker/compose.dev.yml up --build -d

docker-down:
	docker compose -f deploy/docker/compose.dev.yml down
