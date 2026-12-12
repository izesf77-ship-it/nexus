# NEXUS calls: LiveKit media plane (staged deployment artifacts)

**Status: staged in git, not executed.** This directory contains the reviewed
production artifacts for the NEXUS test VPS. The live server
(`85.198.71.15`) is only changed by an operator running
[docs/calls/DEPLOYMENT.md](../../docs/calls/DEPLOYMENT.md) — that document is the
authoritative runbook (phases, exact commands, expected outputs, verification,
rollback, risks). This README is the short overview.

## What this deployment is and is not

| Is | Is not |
|---|---|
| One LiveKit SFU container (pinned tag + digest), bridge network, published RTC ports | No recording, no egress, no ingress, no stream dump |
| Media forwarded in memory, never written to disk or sent to NEXUS | No media bytes or media keys ever reach the NEXUS backend or PostgreSQL |
| 1:1 audio/video only (`room.max_participants: 2`) | No group calls (backend returns `409 calls_not_supported`) |
| Embedded TURN/UDP (3478) + relay ports for blocked-UDP networks | No TURN/TLS: no dedicated certificate/domain, so some corporate networks fail |
| A separate compose project (`nexus-calls`) sharing `nexus_default` | It never recreates/restarts the existing `nexus` project (postgres/api/caddy) |
| Caddy route `/livekit` through the existing Let's Encrypt certificate | No new DNS record, no client rebuild (the API returns `livekit.url`) |

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | LiveKit service: pinned image, ports, network join, 1 CPU / 1.5 GB limits, log caps, healthcheck |
| `livekit.yaml` | SFU config: no egress/recording/ingress/redis/webhooks, 1:1 clamp, ICE/TURN port ranges |
| `Caddyfile.snippet` | the `/livekit` route (already inserted in `deploy/docker/Caddyfile`) + stdin reload/rollback commands |
| `README.md` | this overview |
| `../../deploy/docker/Caddyfile` | production Caddyfile with the `handle_path /livekit/*` block |
| `../../deploy/docker/compose.prod.yml` | production stack; forwards `NEXUS_LIVEKIT_*` to the `api` container |

## Ports

| Port | Protocol | Published | Purpose |
|---|---|---|---|
| 7880 | TCP | **no** | HTTP/WS signalling; only Caddy reaches it inside the docker network |
| 7881 | TCP | yes | ICE over TCP fallback (clients whose UDP is blocked) |
| 50000–50039 | UDP | yes | RTC ICE/UDP (40 ports — a deliberate subset of 50000–60000) |
| 50040–50054 | UDP | yes | embedded TURN relay (must be published or relayed media is dropped) |
| 3478 | UDP | yes | embedded TURN/UDP + STUN |
| 5349 | TCP | no | TURN/TLS is disabled by config |

UFW opens the documented `50000-60000/udp` range (plus `7881/tcp`, `3478/udp`);
the container only publishes the small subset above. **Why:** with Docker's
default userland proxy, every published port spawns one `docker-proxy`
process — publishing all 10 001 UDP ports on a 2 vCPU / 3.9 GB host would
exhaust RAM. See [DEPLOYMENT.md](../../docs/calls/DEPLOYMENT.md) §16 R1 before
changing the ranges; `port_range_*`, `relay_range_*` and the compose `ports`
must always change together.

The public media address is advertised by LiveKit itself via STUN
(`rtc.use_external_ip: true`); the NEXUS API does not need to know it.

## Operator quick reference

Full procedure: [DEPLOYMENT.md](../../docs/calls/DEPLOYMENT.md). The essentials:

```bash
# generate the key pair ONCE with the same pinned image (details: DEPLOYMENT.md §1)
docker run --rm livekit/livekit-server:v1.13.9 generate-keys
# store in /opt/nexus/.env (mode 0600), never in git:
#   NEXUS_LIVEKIT_API_KEY=...
#   NEXUS_LIVEKIT_API_SECRET=...
#   NEXUS_LIVEKIT_URL=wss://nexus.valhalla.zoomix-one.ru/livekit

cd /opt/nexus/repo

# Caddy: pipe the file in via stdin — a plain reload of the bind-mounted
# /etc/caddy/Caddyfile can re-apply a stale file after `git checkout`:
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec -T caddy caddy validate --config - --adapter caddyfile < deploy/docker/Caddyfile
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec -T caddy caddy reload   --config - --adapter caddyfile < deploy/docker/Caddyfile

# firewall (rollback: ufw delete allow ...)
ufw allow 7881/tcp          comment 'nexus livekit ICE/TCP'
ufw allow 3478/udp          comment 'nexus livekit TURN/STUN'
ufw allow 50000:60000/udp   comment 'nexus livekit RTC media'

# media plane: start / stop (never touches the `nexus` project)
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml up -d
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml logs -f livekit
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml down

# verify (host; expect "OK")
curl -sS https://nexus.valhalla.zoomix-one.ru/livekit/
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml ps
docker stats --no-stream nexus-calls-livekit-1
```

A media plane alone is not enough: the `api` container must be recreated with
the three `NEXUS_LIVEKIT_*` variables (already forwarded in
`deploy/docker/compose.prod.yml`) and the API image must come from the release
branch that contains the calls code. Until then every call attempt answers
`503 livekit_unavailable` — fail closed, never a fake token.

## Capacity on the 2 vCPU / 3.9 GB VPS

Hardware facts from `docs/calls/VPS_AUDIT.md`: 2 vCPU, 3.9 GB RAM, 2 GB swap,
public IPv4, load ~0.26 at audit. The container is capped at **1 vCPU /
1.5 GB** (512 MB reservation) so a call burst can never starve chat/auth/PG.

| Workload | Expected on this host |
|---|---|
| 1:1 audio | ~4–6 concurrent calls |
| 1:1 video 720p | **1–2 concurrent calls safely**; 3 is already optimistic |
| Group calls | not offered (`max_participants: 2`, backend refuses group chats) |

Video is the binding constraint: each 1:1 call is two inbound + two outbound
streams and the SFU burns CPU per forwarded packet. These numbers are a
conservative estimate; only a real two-device load test confirms them. Under
saturation LiveKit is capped, so it degrades video quality instead of
OOM-killing the host; the API ends calls by its own timeout/history logic.

No HA: one SFU node. Restarting `nexus-calls` drops in-flight media; call
metadata and history remain in PostgreSQL.

## Safety rules

- Never commit `NEXUS_LIVEKIT_API_SECRET` or any real secret; it lives only in
  `/opt/nexus/.env` (0600) and the container environment.
- No recording/egress/ingress: media is never written to disk (see
  [SECURITY.md](../../docs/calls/SECURITY.md) §3 and §8 checklist).
- Do not restart Caddy for this change — reload via stdin (see above).
- Do not restart PostgreSQL or the API except the planned single `api` recreate
  in the runbook.
- Do not publish `7880`, do not add a Prometheus/debug port without a plan.
- Key rotation: [DEPLOYMENT.md](../../docs/calls/DEPLOYMENT.md) §15.
- Rollback: [DEPLOYMENT.md](../../docs/calls/DEPLOYMENT.md) §14 (API image tag,
  media `down`, UFW deletes, Caddy reload of the pre-deploy backup; the DB is
  left migrated because the migrations are additive).
