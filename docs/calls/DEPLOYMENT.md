# NEXUS calls: deployment guide

Status: **staged, not deployed.** The live VPS (`85.198.71.15`) was audited but
not changed. `deploy/calls/docker-compose.yml` is a separate compose project;
the existing `nexus` containers (api, caddy, postgres) must not be recreated as
part of bringing the media plane up.

This document is the operator-facing companion to `deploy/calls/README.md`
(which has the copy-paste commands) and to [ARCHITECTURE.md](ARCHITECTURE.md)
(which explains the state machine and API). Read the security notes in
[SECURITY.md](SECURITY.md) before opening ports.

## 1. Target environment (measured, not assumed)

From `docs/calls/VPS_AUDIT.md`, measured 2026-12-12:

| Resource | Value | Consequence for calls |
|---|---|---|
| CPU | 2 vCPU (KVM) | the binding constraint; cap LiveKit at 1 vCPU |
| RAM | 3.9 GB total, ~3.2 GB available at audit, 2 GB swap | cap LiveKit at 1.5 GB; never let it compete with PostgreSQL |
| Disk | 39 GB, 33 GB free after docker build-cache cleanup | LiveKit image + logs < 1 GB; **no recording** means media never grows disk |
| Network | public IPv4 on `eth0`; bandwidth not measurable from host | 1:1 video uses 2–4 Mbps egress per call; load-test externally |
| Containers | `nexus-api-1`, `nexus-caddy-1`, `nexus-postgres-1` | do not restart; media plane is additive |
| Firewall | ufw: 22/80/443 only | must open 7881/tcp, 3478/udp, 50000–60000/udp |
| DNS | only `nexus.valhalla.zoomix-one.ru` | use the `/livekit` Caddy path; no new host without DNS |
| Docker | compose v2 present | `deploy/calls/docker-compose.yml` is self-contained |

## 2. Capacity conclusion

**Feasible for 1:1 audio and light 1:1 video; not for group calls.**

| Workload | Expected safe concurrency | Reasoning |
|---|---|---|
| 1:1 audio | ~4–6 simultaneous calls | ~40 kbps/stream; SFU CPU is low |
| 1:1 video 720p | **1–2 simultaneous calls** | ~1.5–2 Mbps per direction, ~2–4 Mbps SFU egress/call; per-packet CPU forwarding |
| Group call | **not offered** | backend refuses non-direct chats; `room.max_participants: 2` |
| Recording/egress | **disabled by design** | would add a second CPU/disk-heavy process; prohibited for the alpha |

The cap is enforced, not aspirational: `deploy/calls/docker-compose.yml` sets
`cpus: "1.0"`, `memory: 1536M` and a 512 MB reservation. A traffic spike
therefore degrades the SFU (congestion control drops video quality) instead of
starving chat/auth/PostgreSQL on the same host. These numbers are a
conservative estimate; they are only confirmed by a real load test with two
external clients on separate networks (see §7).

Not possible on this host without a separate media machine: >2 concurrent 720p
calls, group calls, recording, multi-node HA (needs Redis and at least two SFUs
with a load balancer).

## 3. Topology

```
                    ┌──────────────────────────── host: 85.198.71.15 ──────────┐
 Internet           │                                                           │
   │  443/tcp ──────┼──► nexus-caddy-1 (Let's Encrypt)                          │
   │                │        │ /v1/*  ──► nexus-api-1 :8080   (signalling/tokens)│
   │                │        │ /livekit/* ──► livekit:7880    (docker network)   │
   │                │                          nexus-calls-livekit-1            │
   │  7881/tcp  ────┼─────────────────────────►      (RTC over TCP)             │
   │  3478/udp  ────┼─────────────────────────►      (TURN/STUN)                │
   │  50000-60000/udp ───────────────────────►       (WebRTC media)            │
   │                │  nexus_default network shared by caddy and livekit        │
   └────────────────┴───────────────────────────────────────────────────────────┘
```

Only Caddy terminates TLS for signalling (7880 is not published). Media ports
are raw TCP/UDP by definition and bypass Caddy. The container discovers its
public media address with STUN (`rtc.use_external_ip: true`).

## 4. Pre-flight (no down time, reversible)

1. **Backup** `/opt/nexus/.env`, `deploy/docker/Caddyfile`,
   `deploy/docker/compose.prod.yml`, and confirm a fresh PostgreSQL dump
   (`deploy/scripts/backup.sh`). No new tables are needed beyond the already
   committed migration `0020_calls.sql`, which the `migrate` one-shot service
   applies on the next `up`; take the dump first anyway.
2. **Generate the LiveKit key pair** and put it into `/opt/nexus/.env`
   (`chmod 600`): `NEXUS_LIVEKIT_API_KEY`, `NEXUS_LIVEKIT_API_SECRET`,
   `NEXUS_LIVEKIT_URL=wss://nexus.valhalla.zoomix-one.ru/livekit`.
3. **Forward the three variables to the `api` service** in
   `deploy/docker/compose.prod.yml` (see `deploy/calls/README.md` §1) and
   recreate only `api`. Until LiveKit exists, every call attempt answers
   `503 livekit_unavailable`: safe and honest.
4. **Insert the Caddy `/livekit` block** from `deploy/calls/Caddyfile.snippet`
   and `caddy reload` (no restart). Until LiveKit exists this path returns 502
   — the rest of the site is unaffected.
5. **Open firewall ports** with rollback commands kept:
   `7881/tcp`, `3478/udp`, `50000–60000/udp`.

Steps 2–5 change configuration, not call semantics; they can be reverted
independently.

## 5. Deploy the SFU

```bash
cd /opt/nexus/repo
git pull --ff-only
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml up -d
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml logs --tail 100 livekit
```

Expected log lines: `starting LiveKit server`, `rtc.using external IP`,
`turn server started`, no `egress`/`recording` lines (those services are not
part of this deployment).

The compose project name is `nexus-calls`, so `down` for it cannot touch the
`nexus` project containers. The only host-level change is the published ports
and the external `nexus_default` network attachment.

## 6. Verification checklist

| # | Check | Expected |
|---|---|---|
| 1 | `curl -o /dev/null -w '%{http_code}' https://…/livekit/` | HTTP response from LiveKit (200) |
| 2 | `docker compose … -f deploy/calls/docker-compose.yml ps` | one `livekit` container, `running` |
| 3 | `docker stats --no-stream` | CPU ≤ 100% of one core, RAM < 1.5 GB |
| 4 | `nc -vz 85.198.71.15 7881` | open |
| 5 | `nc -vzu 85.198.71.15 3478` | open |
| 6 | API `POST /v1/chats/{id}/calls` with two test accounts | `201` with `livekit.token` |
| 7 | JWT from #6: `iss` = API key, `sub` = device id, `video.room` = `call_id`, `exp-iat` = 600 s | matches [ARCHITECTURE.md](ARCHITECTURE.md) §6 |
| 8 | Callee device receives `call.invite` on `/v1/ws` | event payload with `status: ringing` |
| 9 | Accept on callee, caller gets `call.accept` | both clients can publish/subscribe audio |
| 10 | 35 s unanswered call | status `missed`, `end_reason: timeout`, `call.end` delivered |
| 11 | Two simultaneous video calls on different networks (load test) | note CPU/RAM/egress; do not exceed host stability |
| 12 | Kill LiveKit mid-call | apps see media loss; call can be ended; no backend crash |

If check 1 returns 502/504: Caddy cannot resolve/reach `livekit`. Confirm both
services share `nexus_default` (`docker network inspect nexus_default`) and the
Caddy block uses `livekit:7880` (Option A) — not localhost.

If audio connects but no video: media ports or external IP advertisement are
wrong. Review `rtc` candidates in the LiveKit log; fall back to
`use_external_ip: false` + `node_ip: 85.198.71.15`, or test with `rtc.udp_port`
single-port mode as an experiment (requires publishing that one port instead of
the range and keeping both files in sync).

## 7. Testing the real media path (required before alpha)

1. Put two phones on **different** networks (e.g. mobile data + home Wi-Fi).
2. Call from A to B, accept, talk 60 s, toggle camera, hang up.
3. Repeat with B behind a network that blocks UDP (VPN) to exercise TURN
   (`turnserver … allocation` in the logs) and ICE/TCP (7881).
4. Measure on the host while 1 and 2 calls are active:
   `docker stats --no-stream nexus-calls-livekit-1`, `iftop`/`nload` for egress,
   and watch the API latency. Record the point where ram/cpu approach the caps.
5. Only then adjust the documented concurrency; the cap in compose is the
   safety net, not a target.

No load test has been run yet; the capacity table in §2 is an engineering
estimate until step 4 is done.

## 8. Rollback

Fastest (media off, API keeps serving and answers `503 livekit_unavailable`):

```bash
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml down
ufw delete allow 50000:60000/udp
ufw delete allow 3478/udp
ufw delete allow 7881/tcp
# remove the /livekit block from deploy/docker/Caddyfile
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec caddy caddy reload --config /etc/caddy/Caddyfile
# optionally remove the three NEXUS_LIVEKIT_* lines and recreate api
```

Full rollback of the code path is not needed for safety: without LiveKit
configuration the call endpoints are inert (`503`), and the migration is
additive (new tables only). If the repository itself must be rolled back, the
new `calls`/`call_participants` tables are simply unused by the older binary.

## 9. Known deployment limitations

- No `calls.`/`livekit.` DNS record: the recommended ingress is a subpath
  (`/livekit`) of the main domain; if a subdomain is added later, switch
  `NEXUS_LIVEKIT_URL` and the Caddy block together (clients read the URL from
  the API, so no app rebuild is needed).
- No TURN/TLS (needs a dedicated certificate and port 443 or 5349): the most
  restrictive corporate firewalls will still fail. TURN/UDP on 3478 covers
  most of them.
- No HA: one SFU node; a restart drops in-flight media (call metadata remains).
  Multi-node needs Redis and a load balancer for signalling — deliberately out
  of scope for a 2 vCPU host.
- Docker userland proxy with a 10 000-port UDP range is wasteful on 2 vCPU;
  `userland-proxy: false` in `/etc/docker/daemon.json` or host networking are
  the documented alternatives (they change how Caddy reaches LiveKit: decide
  once, document in `/opt/nexus/`).
- Mobile clients must ship with this backend and know `NEXUS_LIVEKIT_URL` only
  through API responses; nothing is hardcoded in the app.
