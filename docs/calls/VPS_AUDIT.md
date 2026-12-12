# NEXUS VPS audit (calls/push stage)

Measured 2026-12-12 on `85.198.71.15` (`nexus-api`).

| Parameter | Value |
|---|---|
| OS | Ubuntu 22.04, kernel 5.15.0-204-generic x86_64 |
| CPU | 2 vCPU |
| RAM | 3.9 GB total, ~3.2 GB available, 2 GB swap |
| Disk before cleanup | 39 GB, 32 GB used, 7.5 GB free (81%) |
| Disk after `docker builder prune` | 39 GB, 5.9 GB used, **33 GB free (16%)** |
| Docker | installed, compose v2, 3 running containers |
| Containers | `nexus-api-1`, `nexus-caddy-1`, `nexus-postgres-1` |
| Public IPv4 | 85.198.71.15 (eth0) |
| Domains | `nexus.valhalla.zoomix-one.ru` → 85.198.71.15; no wildcard/subdomain for calls |
| TLS | Caddy, Let's Encrypt, ports 80/443 |
| Firewall (ufw) | active: 22/tcp, 80/tcp, 443/tcp only |
| Load at audit | ~0.26 / 0.12 / 0.04, uptime 8 days |
| Docker images | 742 MB total; build cache was **27.2 GB**, reclaimed |
| PostgreSQL | 17-alpine, healthy, data on `/var/lib/docker/volumes/nexus_pgdata` |

## Capacity conclusion

- LiveKit SFU is feasible on this host for **1:1 audio and light 1:1 video** with CPU limits;
  2 vCPU is the binding constraint. Expect roughly 1–2 concurrent 720p calls safely,
  more for audio-only, before NEXUS backend latency suffers. This is an estimate until
  load-tested with real media; no promise is made.
- Disk is no longer a blocker after reclaiming Docker build cache (33 GB free). LiveKit
  image plus config is far below 1 GB. Recording/egress must stay disabled so media is
  never written.
- Network: public IPv4 present; available bandwidth and packet loss were not measurable
  from the host without a second endpoint, so call quality must be load-tested.
- No Redis is installed; a single LiveKit instance does not require it. Multi-instance
  or horizontal presence would, and is out of scope for this host.
- DNS: only the main domain exists. Until a `calls.` subdomain or wildcard is created,
  LiveKit must be exposed through the existing Caddy host under a path (`/livekit`) and
  dedicated RTC ports, not a new hostname.

## Ports needed when LiveKit is deployed

- 7880/tcp — HTTP/WS API, proxied by Caddy (not exposed directly).
- 7881/tcp — RTC over TCP.
- 50000–60000/udp — WebRTC media.
- 3478/udp — TURN (only if embedded TURN is enabled).
- 5349/tcp — TURN/TLS (only if enabled).

UFW currently blocks all but 22/80/443. Opening RTC ports is a production change and must
be done with a rollback step; existing containers must not be restarted.

## Safety notes

- Backup `/opt/nexus/.env`, Caddyfile and compose before any change.
- Do not enable recording, egress, or stream archiving.
- Do not commit LiveKit API secret, APNs `.p8`, or FCM service account JSON.
