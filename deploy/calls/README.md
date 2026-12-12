# NEXUS calls: LiveKit media plane (staging artifacts)

**Status: not deployed.** This directory is a reviewed, staged deployment for the
NEXUS test VPS. The live server (`85.198.71.15`) was **not** changed by this
work: its `.env`, Caddyfile, firewall and the three running containers are
untouched. Deployment is a separate, reversible operator step described below.

The backend signalling is already in the repository (`internal/mvp/calls.go`,
`internal/mvp/call_tokens.go`, migration `0020_calls.sql`); it works without
LiveKit by answering `503 livekit_unavailable` on any call attempt. This
directory adds the media server that makes calls actually connect.

## What this deployment is and is not

| Is | Is not |
|---|---|
| One LiveKit SFU container, bridge network, published RTC ports | No recording, no egress, no ingress, no stream dump |
| Media forwarded in memory, never written to disk or sent to NEXUS | No media bytes or media keys ever reach the NEXUS backend or PostgreSQL |
| 1:1 audio/video only (`room.max_participants: 2`) | No group calls (backend returns `409 calls_not_supported`) |
| TURN/UDP (3478) fallback for blocked-UDP networks | No TURN/TLS: no dedicated certificate/domain, so some corporate networks fail |
| A separate compose project (`nexus-calls`) | It does not modify, restart or reconfigure the existing `nexus` project |

## Ports

| Port | Protocol | Published | Purpose |
|---|---|---|---|
| 7880 | TCP | **no** | HTTP/WS signalling; only Caddy reaches it over the docker network |
| 7881 | TCP | yes | ICE over TCP fallback (clients whose UDP is blocked) |
| 50000–60000 | UDP | yes | WebRTC media (each 1:1 call uses a few ports) |
| 3478 | UDP | yes | Embedded TURN/UDP + STUN |
| 5349 | TCP | no | TURN/TLS is disabled by config |

The public media host is advertised to clients by LiveKit itself via STUN
(`rtc.use_external_ip: true`); the NEXUS API does not know or need it.

## Prerequisites

- Docker Engine with Compose v2 on the host (already present per
  `docs/calls/VPS_AUDIT.md`).
- The existing NEXUS stack is up: `nexus-api-1`, `nexus-caddy-1`,
  `nexus-postgres-1`, network `nexus_default`.
- `NEXUS_DOMAIN` resolves to the host and Caddy serves it with a Let's Encrypt
  certificate.
- No `calls.`/`livekit.` subdomain exists yet, so the recommended ingress is the
  `/livekit` path under the existing domain (see `Caddyfile.snippet`, Option A).

## 1. Generate the API key pair

The key pair is shared by LiveKit and the NEXUS API: LiveKit uses it to validate
tokens, the API uses it to sign them. Generate once and store in
`/opt/nexus/.env` (mode `0600`), never in git:

```bash
docker run --rm livekit/livekit-server generate-keys
# API Key:    <key>
# API Secret: <secret>     (>= 32 chars; keep exactly as printed)
```

Add to `/opt/nexus/.env`:

```dotenv
# --- Calls (LiveKit) -------------------------------------------------------
NEXUS_LIVEKIT_API_KEY=<key>
NEXUS_LIVEKIT_API_SECRET=<secret>
# What the API returns to clients in `livekit.url` (Option A path form):
NEXUS_LIVEKIT_URL=wss://nexus.valhalla.zoomix-one.ru/livekit
```

For the *existing* API container to see them, the `api` service in
`deploy/docker/compose.prod.yml` must forward these three variables (compose
only passes variables that are listed explicitly). That is a small, reviewable
edit to the production compose file; it does **not** need a media-plane change,
and the API behaves exactly as today until a call is attempted:

```yaml
      NEXUS_LIVEKIT_API_KEY: ${NEXUS_LIVEKIT_API_KEY:-}
      NEXUS_LIVEKIT_API_SECRET: ${NEXUS_LIVEKIT_API_SECRET:-}
      NEXUS_LIVEKIT_URL: ${NEXUS_LIVEKIT_URL:-}
```

Recreate only the API service after adding them:

```bash
cd /opt/nexus/repo
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml up -d api
```

Rollback: remove the three lines and `up -d api` again; calls return to
`503 livekit_unavailable`.

## 2. Add the Caddy route

Insert the Option A block from `Caddyfile.snippet` into the
`{$NEXUS_DOMAIN}` site block of `deploy/docker/Caddyfile`, before the catch-all
static `handle` and reload without a restart:

```bash
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec caddy caddy reload --config /etc/caddy/Caddyfile
```

Rollback: delete the block and reload again.

## 3. Open the media ports

UFW currently allows only 22/80/443 (`docs/calls/VPS_AUDIT.md`). Add the RTC and
TURN rules **and keep the rollback lines**:

```bash
ufw allow 7881/tcp          comment 'nexus livekit ICE/TCP'
ufw allow 3478/udp          comment 'nexus livekit TURN/STUN'
ufw allow 50000:60000/udp   comment 'nexus livekit RTC media'
ufw status numbered

# rollback
ufw delete allow 7881/tcp
ufw delete allow 3478/udp
ufw delete allow 50000:60000/udp
```

Only 7881/3478/50000–60000 are new; 7880 stays unexposed.

> Docker publishes ports with its own netfilter rules, so these `ufw allow`
> rules are the host firewall policy. If the host uses
> `net.ipv4.ip_forward=1` with Docker's `DOCKER-USER` chain restrictions,
> whitelist them there instead.

## 4. Start the media plane

```bash
cd /opt/nexus/repo
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml up -d
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml logs -f livekit
```

Compose fails immediately if either key is missing from the env file
(`:?` guards), so a half-configured media server cannot start silently.

## 5. Verify

```bash
# signalling path through Caddy + TLS (expect an HTTP response from LiveKit)
curl -sS -o /dev/null -w '%{http_code}\n' https://nexus.valhalla.zoomix-one.ru/livekit/

# container and resource limits
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml ps
docker stats --no-stream nexus-calls-livekit-1

# RTC ports are reachable from outside (run on another machine)
nc -vz 85.198.71.15 7881
nc -vzu 85.198.71.15 3478
```

Then exercise a real call from two clients on different networks
(mobile data + Wi-Fi). The API response for `POST /v1/chats/{id}/calls` and
`POST /v1/calls/{id}/accept` contains `livekit.url` + `livekit.token`; the app
must connect to `wss://<domain>/livekit` with the room name equal to `call_id`.

## 6. Stop / rollback

```bash
# media off, existing containers untouched
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml down
# then optionally remove the three API env vars + recreate api and the Caddy block
```

`docker compose down` for `nexus-calls` cannot stop or remove the `nexus`
project's containers: they belong to a different compose project.

## Capacity on the 2 vCPU / 3.8 GB VPS

Hardware facts from `docs/calls/VPS_AUDIT.md`: 2 vCPU, 3.9 GB RAM (~3.2 GB
available at audit), 2 GB swap, public IPv4, load ~0.26 at audit time. LiveKit
is CPU- and bandwidth-bound (it forwards media; it does not transcode), and the
NEXUS API + PostgreSQL + Caddy already share the host.

The container is capped at **1 vCPU / 1.5 GB** (reservation 512 MB) so a call
burst can never starve chat/auth. Expected behaviour under that cap:

| Workload | Expected on this host |
|---|---|
| 1:1 audio | ~4–6 concurrent calls (each direction ~40 kbps) |
| 1:1 video 720p | **1–2 concurrent calls safely**; 3 is already optimistic |
| Group calls | not offered: `room.max_participants: 2`, backend refuses group chats |

Why video is the binding constraint: each 1:1 call is two inbound + two
outbound streams (~1.5–2 Mbps each direction, ~2–4 Mbps server egress), and the
SFU burns CPU per packet forwarded. The VPS network bandwidth was not measurable
from the host without a second endpoint (audit), so 1–2 video calls is a
conservative starting point, not a promise: load-test from two external clients
before raising expectations.

Resource behaviour if the host is saturated: LiveKit is capped, so it degrades
(queues, drops video quality via congestion control) instead of OOM-killing the
host; chat and auth keep running. The API still ends calls after their normal
timeout. There is no second SFU node, so there is no HA: a container restart
drops live calls (they remain in history as `ended`/`failed` metadata).

Docker specific notes:

- Publishing the UDP range with the default userland proxy means ~10 000 small
  `docker-proxy` processes/threads. On a 2 vCPU box, set
  `/etc/docker/daemon.json` `{ "userland-proxy": false }` (needs a docker
  restart, plan it) or use `network_mode: host`. Both are documented alternatives
  and change how Caddy reaches `livekit:7880`, so do not mix them blindly.
- If LiveKit advertises the wrong media address (STUN behind provider NAT), set
  `rtc.use_external_ip: false` and `rtc.node_ip: 85.198.71.15` in
  `livekit.yaml`, then restart only `nexus-calls`.
- Logs are capped at 10 MB × 3 per container; no recording is enabled anywhere,
  so the disk growth from calls is effectively zero (metadata rows only).

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | LiveKit service, ports, network join, resource limits |
| `livekit.yaml` | SFU config: no egress/recording, 1:1 clamp, TURN/UDP |
| `Caddyfile.snippet` | `/livekit` path (recommended) or dedicated subdomain |
| `README.md` | this runbook |
| `../../docs/calls/` | architecture, deployment, security docs |
