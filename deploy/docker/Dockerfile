# syntax=docker/dockerfile:1

FROM golang:1.24-alpine AS build
WORKDIR /src
COPY go.mod go.sum* ./
RUN go mod download
COPY . .
ARG VERSION=dev
RUN CGO_ENABLED=0 go build -trimpath \
    -ldflags "-s -w -X github.com/nexusgram/nexus/internal/platform/version.version=${VERSION}" \
    -o /out/nexusd ./cmd/nexusd

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/nexusd /usr/local/bin/nexusd
USER nonroot:nonroot
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/nexusd"]
