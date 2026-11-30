# NEXUS — build and development tasks.
# Toolchain: Go 1.24+ (see go.mod). No Makefile features beyond POSIX make.

BINARY      := nexusd
GO          ?= go
VERSION     ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS     := -s -w -X github.com/nexusgram/nexus/internal/platform/version.version=$(VERSION)

.PHONY: all build run test test-race lint vet fmt tidy clean migrate-up migrate-down docker-build

all: build

build:
	$(GO) build -trimpath -ldflags "$(LDFLAGS)" -o bin/$(BINARY) ./cmd/nexusd

run:
	$(GO) run ./cmd/nexusd

test:
	$(GO) test ./... -count=1

test-race:
	$(GO) test -race ./... -count=1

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
	docker build -f deploy/docker/Dockerfile -t nexusd:$(VERSION) .
