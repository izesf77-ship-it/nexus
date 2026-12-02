# syntax=docker/dockerfile:1

# The API server is cmd/nexus-mvp. cmd/nexusd is the Stage-1 skeleton: it only
# serves /healthz, /readyz, /version and /v1/config, so an image built from it
# answers 404 to every /v1/accounts, /v1/auth/login and /v1/chats call. That is
# exactly what the previous image did, which is why no account could be created
# on a deployed instance.
FROM golang:1.26-alpine AS build
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .
ARG VERSION=dev
RUN CGO_ENABLED=0 go build -trimpath \
        -ldflags "-s -w -X github.com/nexusgram/nexus/internal/platform/version.version=${VERSION}" \
        -o /out/nexus-mvp ./cmd/nexus-mvp \
    && GOBIN=/out CGO_ENABLED=0 go install github.com/pressly/goose/v3/cmd/goose@v3.30.2 \
    && mkdir -p /out/blobs

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/nexus-mvp /usr/local/bin/nexus-mvp
# Migrations ship with the image so `goose ... up` can run as a one-shot
# container before the API starts, without a checkout on the host.
COPY --from=build /out/goose /usr/local/bin/goose
COPY --from=build /src/migrations /migrations
# The blob directory has to exist in the image with the runtime user's
# ownership: Docker seeds a fresh named volume from it. Without this the volume
# is root:root and every attachment upload fails with EACCES.
COPY --from=build --chown=nonroot:nonroot /out/blobs /data/blobs
USER nonroot:nonroot
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/nexus-mvp"]
