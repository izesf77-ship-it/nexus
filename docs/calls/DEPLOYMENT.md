# NEXUS calls: production deployment runbook (LiveKit v1.13.9 + NEXUS API)

Status: **staged in git, not executed by the repository.** This is the exact
operator procedure for the test VPS (`85.198.71.15`,
`nexus.valhalla.zoomix-one.ru`). Nothing here is automatic; run it in a single
SSH session, top to bottom, and stop at the first command whose output does not
match the expected result.

Companion documents:

| Document | Content |
|---|---|
| `deploy/calls/docker-compose.yml` | the pinned media-plane compose file |
| `deploy/calls/livekit.yaml` | the SFU config (no recording/egress/ingress) |
| `deploy/calls/Caddyfile.snippet` | the `/livekit` route + reload/rollback commands |
| `deploy/docker/Caddyfile` | production Caddyfile — the route is already inserted |
| `deploy/docker/compose.prod.yml` | production stack — API LiveKit env pass-through added |
| [ARCHITECTURE.md](ARCHITECTURE.md) | signalling/state machine, token format, API |
| [SECURITY.md](SECURITY.md) | threat model, token handling, deployment checklist |
| [VPS_AUDIT.md](VPS_AUDIT.md) | hardware/firewall audit this plan is sized for |

## 0. What is deployed, what is touched, what is not

| # | Change | Where | Service impact |
|---|---|---|---|
| 1 | LiveKit SFU v1.13.9 added, pinned tag+digest, 1 CPU / 1.5 GB cap, no recording/egress/ingress, embedded TURN/UDP, capped logs | `deploy/calls/*` | **new** compose project `nexus-calls`; existing containers not restarted |
| 2 | Caddy `/livekit` route (same TLS cert, same host) | `deploy/docker/Caddyfile` | `caddy reload` only — **no Caddy restart, no certificate re-issuance** |
| 3 | API receives `NEXUS_LIVEKIT_API_KEY/SECRET/URL` | `deploy/docker/compose.prod.yml` | `api` container recreated once (~2–5 s). postgres/caddy untouched |
| 4 | API image rebuilt from `release-alpha` | one-shot `migrate` + `api` | same `api` recreate; migrations run before it starts |
| 5 | Migrations `0020_calls` then `0021_push` (and any earlier pending) | PostgreSQL | additive DDL, no downtime, fresh DB dump first |
| 6 | Firewall opens `7881/tcp`, `3478/udp`, `50000-60000/udp` | UFW | additive, live |
| 7 | `NEXUS_LIVEKIT_*` added to `/opt/nexus/.env` | env file | no impact until the API is recreated |

**Not done, deliberately:** no recording, no egress/ingress containers, no media
written to disk, no Redis, no PostgreSQL restart, no Caddy restart, no Docker
daemon restart/`daemon.json` change, no HA, no TURN/TLS. If the repository's
`release-alpha` contains no call-related code beyond these artifacts, the
deployment is still safe: without the three keys the API keeps answering
`503 livekit_unavailable` (fail closed).

Deployment order is chosen so that **no call can be in flight when the API is
recreated**: the media plane starts first, but the API only begins issuing
join tokens after Phase 7. For a 1:1 alpha there is therefore no user-visible
call interruption.

## 1. Generate the LiveKit API key pair

The key pair is shared: LiveKit verifies tokens, the API signs them. Generate it
**once** on the host with the same pinned image and store it only in
`/opt/nexus/.env`. Never paste it into git, chat, CI logs or an issue tracker.

The output format of `livekit-server generate-keys` (v1.13.9) is exactly:

```text
API Key:  API<12 alphanumeric chars>
API Secret: <43-char base62 secret>
```

The first `docker run` below pulls the pinned image (~43 MB) from Docker Hub;
Phase 4 later re-verifies that the tag still resolves to the pinned digest, so a
key-generation image cannot silently differ from the one serving calls.

Run as root, in one shell (the `$TS`/`$BACKUP` values are reused by later
phases; if the shell is reconnected, re-derive them from
`ls -d /var/backups/nexus/calls-deploy-*`):

```bash
umask 077
export TS=$(date -u +%Y%m%dT%H%M%SZ)
export BACKUP=/var/backups/nexus/calls-deploy-$TS
install -d -m 700 "$BACKUP"

# 1a. refuse to overwrite an existing pair: generating twice rotates the keys
grep -q '^NEXUS_LIVEKIT_API_KEY=' /opt/nexus/.env && {
  echo "STOP: NEXUS_LIVEKIT_* already in /opt/nexus/.env (see §15 for rotation)"; exit 1; }

# 1b. generate into a root-only temp file; do NOT print the secret to the terminal
docker run --rm livekit/livekit-server:v1.13.9 generate-keys > /root/.lk-keys.$TS

# 1c. inspect the shape with the secret redacted, then parse
sed -E 's/^(API Secret: ).*/\1<redacted>/' /root/.lk-keys.$TS
KEY=$(sed -n 's/^API Key: *//p' /root/.lk-keys.$TS)
SECRET=$(sed -n 's/^API Secret: *//p' /root/.lk-keys.$TS)
case "$KEY" in API*) : ;; *) echo "STOP: unexpected API key format"; exit 1 ;; esac
[ "$(printf %s "$SECRET" | wc -c)" -ge 32 ] || { echo "STOP: secret shorter than 32 chars"; exit 1; }

# 1d. append the three variables (URL is public, key/secret are not)
cp -p /opt/nexus/.env "$BACKUP/nexus.env"          # rollback copy (BACKUP is 0700)
DOMAIN=$(sed -n 's/^NEXUS_DOMAIN=//p' /opt/nexus/.env)
[ -n "$DOMAIN" ] || { echo "STOP: NEXUS_DOMAIN missing from /opt/nexus/.env"; exit 1; }
printf '\n# --- Calls media plane (LiveKit v1.13.9) ------------------------------------\n' >> /opt/nexus/.env
printf 'NEXUS_LIVEKIT_API_KEY=%s\n' "$KEY" >> /opt/nexus/.env
printf 'NEXUS_LIVEKIT_API_SECRET=%s\n' "$SECRET" >> /opt/nexus/.env
printf 'NEXUS_LIVEKIT_URL=wss://%s/livekit\n' "$DOMAIN" >> /opt/nexus/.env
chmod 600 /opt/nexus/.env
shred -u /root/.lk-keys.$TS 2>/dev/null || rm -f /root/.lk-keys.$TS

# 1e. verify without printing the secret: 3 lines, and the URL is the ws path
grep -c '^NEXUS_LIVEKIT_' /opt/nexus/.env                       # expect: 3
grep '^NEXUS_LIVEKIT_URL=' /opt/nexus/.env                      # expect: wss://<domain>/livekit
```

`NEXUS_LIVEKIT_URL` is what the API returns to the mobile client in
`livekit.url`; it must be `wss://` and must end with `/livekit` because Caddy
serves the SFU under that path (Option A, see `Caddyfile.snippet`). If a
dedicated `livekit.` subdomain is added later, change this value and the Caddy
block together (§17).

Rollback for this phase (only safe before Phase 7; if the API has already been
recreated with keys, see §15 instead): restore `$BACKUP/nexus.env` over
`/opt/nexus/.env`, `chmod 600`.

## 2. Target environment (measured, not assumed)

From `docs/calls/VPS_AUDIT.md` and the existing stand documentation:

| Resource | Value | Consequence for calls |
|---|---|---|
| CPU | 2 vCPU (KVM) | binding constraint; LiveKit capped at 1 vCPU |
| RAM | 3.9 GB total, 2 GB swap | LiveKit capped at 1.5 GB; never let it compete with PostgreSQL |
| Disk | 39 GB, ~33 GB free after cleanup | pinned LiveKit image (~43 MB) + build cache; recheck ≥ 5 GB free before Phase 6 |
| Network | public IPv4 `85.198.71.15` on eth0; bandwidth not measurable from host | 1:1 video is 2–4 Mbps egress/call; load-test externally |
| Existing containers | `nexus-api-1`, `nexus-caddy-1`, `nexus-postgres-1` (project `nexus`) | must not be restarted; media plane is additive |
| Docker network | `nexus_default` | LiveKit joins it as `livekit` so Caddy can proxy |
| DNS/TLS | only `nexus.valhalla.zoomix-one.ru` | same host, `/livekit` path, existing Let's Encrypt certificate |
| Firewall | UFW active: 22/80/443 only | add media/TURN ports with rollback lines |
| Deploy checkout | `/opt/nexus/repo` (git clone), env file `/opt/nexus/.env` (0600) | `git fetch --prune origin` + detached checkout |
| Docker Compose | Compose v2, `deploy.resources.limits` honoured | verified in Phase 5 |

Nothing else on the host changes: no `dockerd` restart, no `daemon.json` edit,
no Caddy restart, no PostgreSQL restart.

## 3. Preconditions — check before touching anything

```bash
ssh -i ~/.ssh/nexus_vps root@85.198.71.15
cd /opt/nexus/repo

# 3a. the release commit with these artifacts is on origin/release-alpha
git fetch --prune origin
git log -1 --format='%H %s' origin/release-alpha
#    (the lead pushes the release commit; the runbook below deploys whatever
#     origin/release-alpha points at, and records the SHA in Phase 0/1)

# 3b. files this runbook needs must exist in that commit
git show --stat origin/release-alpha | grep -E 'deploy/calls/|deploy/docker/(Caddyfile|compose.prod.yml)|docs/calls/DEPLOYMENT.md'

# 3c. disk/RAM headroom for the image build (Phase 6) and the pinned pull
df -h /; free -m; nproc

# 3d. the media ports are free on the host right now
ss -lunp | grep -E ':(3478|5000[0-9]|500[1-5][0-9])\b' || echo 'media UDP ports free'
ss -ltnp | grep ':7881\b' || echo '7881/tcp free'

# 3e. no other deploy in progress
git -C /opt/nexus/repo status --porcelain      # must be empty
docker ps --format '{{.Names}} {{.Status}}'     # only nexus-postgres-1/api-1/caddy-1 + migrate exited
```

If `git status` is not empty, **STOP**: someone else has uncommitted work on the
host. If a required file is absent from `origin/release-alpha`, **STOP** and ask
for the commit to be pushed (do not copy individual code files onto the host —
the API image must be built from the release commit).

Optional: schedule in a low-traffic window. This deploy causes one 2–5 s API
outage and no call can be in flight during it (§0), but registered clients will
reconnect their websockets.

## 4. Phase 0 — preflight snapshot and backups (read-only, reversible)

```bash
export TS=$(date -u +%Y%m%dT%H%M%SZ)
export BACKUP=/var/backups/nexus/calls-deploy-$TS
export DOMAIN=$(sed -n 's/^NEXUS_DOMAIN=//p' /opt/nexus/.env)
install -d -m 700 "$BACKUP"
cd /opt/nexus/repo

# 4a. record the exact pre-deploy state (evidence + rollback source)
git status --porcelain                     > "$BACKUP/git-status.txt"
git rev-parse HEAD                         > "$BACKUP/pre-deploy-head.txt"
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml ps \
                                           > "$BACKUP/compose-ps.before.txt"
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' \
                                           > "$BACKUP/docker-ps.before.txt"
docker inspect nexus-api-1    --format '{{.Image}}' > "$BACKUP/api-image.before"
docker inspect nexus-caddy-1  --format '{{.State.StartedAt}}' > "$BACKUP/caddy-started.before"
docker inspect nexus-api-1    --format '{{.State.StartedAt}}' > "$BACKUP/api-started.before"
docker inspect nexus-postgres-1 --format '{{.State.StartedAt}}' > "$BACKUP/pg-started.before"
docker exec nexus-postgres-1 psql -U nexus -d nexus -Atc \
  "SELECT max(version_id) FROM goose_db_version WHERE is_applied;" \
                                           > "$BACKUP/goose-version.before"
ufw status numbered                        > "$BACKUP/ufw.before.txt"
{ pgrep -c docker-proxy 2>/dev/null || true; } > "$BACKUP/docker-proxy-count.before"
free -m                                    > "$BACKUP/free.before.txt"
df -h /                                    > "$BACKUP/df.before.txt"

# 4b. configuration backups (rollback sources, see §14)
cp -p deploy/docker/Caddyfile            "$BACKUP/Caddyfile"
cp -p deploy/docker/compose.prod.yml     "$BACKUP/compose.prod.yml"
cp -p /opt/nexus/.env                    "$BACKUP/nexus.env"
# the RUNNING Caddy config as Caddy saved it (authoritative rollback: the repo
# file can be newer/older than what the container actually loaded). It is JSON;
# §14 feeds it back via `caddy reload --config -`.
docker exec nexus-caddy-1 cat /config/caddy/autosave.json \
                                         > "$BACKUP/caddy-autosave.before.json"
python3 -c 'import json,sys; json.load(open(sys.argv[1])); print("caddy running config snapshot ok")' \
  "$BACKUP/caddy-autosave.before.json"

# 4c. baseline of the API behaviour this deploy changes: 404 means the current
#     live image has no call routes (expected); 401 means an earlier deploy
#     already shipped them. Record whatever you get — after Phase 7 it must be 401.
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null \
  -w 'call route before: %{http_code}\n' \
  -X POST -H 'Content-Type: application/json' -d '{}' \
  "https://$DOMAIN/v1/chats/00000000000000000000000000/calls" \
  | tee "$BACKUP/call-route.before.txt"

# 4d. keep the exact pre-deploy API image under a rollback tag
docker tag "$(cat "$BACKUP/api-image.before")" "nexus-api:pre-calls-$TS"

# 4e. fresh, verified PostgreSQL dump (online: no downtime, no container restart)
bash deploy/scripts/backup.sh | tee "$BACKUP/db-backup.log"
#    expect one line "ok /var/backups/nexus/nexus-<TS>.dump <size>"; the script
#    verifies the dump with `pg_restore -l` before reporting success
#    equivalent one-liner if the script is unavailable:
#      docker exec nexus-postgres-1 pg_dump -U nexus -d nexus -Fc > /var/backups/nexus/nexus-$TS.dump
#      docker exec -i nexus-postgres-1 pg_restore -l < /var/backups/nexus/nexus-$TS.dump > /dev/null

sha256sum "$BACKUP"/* > "$BACKUP/SHA256SUMS"
ls -la "$BACKUP"
```

Expected: `$BACKUP` (mode 0700) contains the snapshots, the old API image ID,
the rollback image tag `nexus-api:pre-calls-$TS`, and the DB dump log. The
`nexus.env` copy contains secrets: keep it root-only, never copy it off-host
except into the operator's password manager.

**Stop condition:** if `db-backup.log` does not end in `ok`, stop — migrations
must not run without a verified dump.

## 5. Phase 1 — update the host checkout to the release commit

Read-only for the running services; nothing restarts here.

```bash
cd /opt/nexus/repo
git fetch --prune origin
git checkout --detach origin/release-alpha
git status --porcelain              # expect empty
git log -1 --stat                   # review the deploy commit
DEPLOY_SHA=$(git rev-parse HEAD)
echo "$DEPLOY_SHA" | tee "$BACKUP/deploy-sha.txt"

# the release must build on the audited base commit (informational; if the lead
# rebased/squashed, compare with the SHA they announced instead of stopping)
git merge-base --is-ancestor 0af5c0c2cfc60ba343881f97af606bf99e05ff84 HEAD \
  && echo "base commit present"

# these three greps are the acceptance check that the artifacts arrived
grep -q 'handle_path /livekit' deploy/docker/Caddyfile && echo "caddy route present"
grep -q 'NEXUS_LIVEKIT_API_KEY' deploy/docker/compose.prod.yml && echo "api env pass-through present"
test -f deploy/calls/docker-compose.yml -a -f deploy/calls/livekit.yaml && echo "media plane files present"

# both compose files must parse with the real env file (catches missing guards)
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml config -q && echo "prod compose ok"
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml config -q && echo "calls compose ok"
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml config --services
#    expect exactly: livekit
docker network ls --format '{{.Name}}' | grep -qx nexus_default && echo "nexus_default present"
```

Rollback for this phase: `git checkout --detach "$(cat "$BACKUP/pre-deploy-head.txt")"`.
No service has been changed yet.

## 6. Phase 2 — Caddy `/livekit` route (reload, never restart)

The route is already in the release Caddyfile, so this phase only validates and
reloads it. Caddy reload is atomic: an invalid config is rejected and the old
config keeps serving. **Pipe the file in via stdin**; do not let Caddy read the
bind-mounted `/etc/caddy/Caddyfile`, because `git checkout` replaced that file
by rename and the container can still see the old inode (stale file). This is
the exact reason the snippet in `deploy/calls/Caddyfile.snippet` uses
`--config -`.

```bash
cd /opt/nexus/repo

# 6a. validate the file from the checkout (does not touch the running instance)
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec -T caddy caddy validate --config - --adapter caddyfile \
  < deploy/docker/Caddyfile
#    expect the final line: Valid configuration

# 6b. apply it atomically
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec -T caddy caddy reload --config - --adapter caddyfile \
  < deploy/docker/Caddyfile
#    expect exit code 0 (Caddy logs "using config from stdin" while applying)

# 6c. the rest of the site is unchanged; the calls path is handled but the SFU
#     does not exist yet — only this one path may error right now
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'healthz: %{http_code}\n' "https://$DOMAIN/healthz"   # 200
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'site:    %{http_code}\n' "https://$DOMAIN/"         # 200
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'livekit: %{http_code}\n' "https://$DOMAIN/livekit/" # 5xx/error is expected now

# 6d. prove no restart happened
docker inspect nexus-caddy-1 --format '{{.State.StartedAt}}'
[ "$(docker inspect -f '{{.State.StartedAt}}' nexus-caddy-1)" = "$(cat "$BACKUP/caddy-started.before")" ] \
  && echo "caddy NOT restarted"
```

Rollback for this phase: put back the exact config Caddy was running before
this deploy (saved as JSON in Phase 0), still without a restart:

```bash
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec -T caddy caddy validate --config - < "$BACKUP/caddy-autosave.before.json"
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  exec -T caddy caddy reload   --config - < "$BACKUP/caddy-autosave.before.json"
```

Fallback if that JSON is missing: reload the pre-deploy Caddyfile text with
`--adapter caddyfile < "$BACKUP/Caddyfile"` (same two commands).

## 7. Phase 3 — firewall (UFW)

Only these three are new; 22/80/443 stay as they are. Do not run
`ufw --force reset`/`ufw reload` — adding rules is live and sufficient.

```bash
ufw allow 7881/tcp          comment 'nexus livekit ICE/TCP'
ufw allow 3478/udp          comment 'nexus livekit TURN/STUN'
ufw allow 50000:60000/udp   comment 'nexus livekit RTC media'
ufw status numbered
#    expect the three rules present (plus the pre-existing 22/80/443)

ufw status | grep -E '(7881|3478|50000)' 
```

Why the UFW rule is broader than what Docker publishes: the container publishes
`50000-50039/udp` (ICE) and `50040-50054/udp` (TURN relay) — a deliberate
subset, see §16 risk R1 — while the firewall policy opens the documented
`50000-60000/udp` range. Ports in that range that are not published simply have
no listener on the host. Also note: Docker's published ports are DNAT'ed by
Docker's own netfilter rules and largely bypass UFW's INPUT chain; the
authoritative way to close media is `nexus-calls down` (§14), the UFW rules are
the host's declared policy.

Rollback for this phase (keep these lines with the deploy log):

```bash
ufw delete allow 7881/tcp
ufw delete allow 3478/udp
ufw delete allow 50000:60000/udp
```

## 8. Phase 4 — pull and validate the pinned LiveKit image

No service changes; a failed validation leaves the host exactly as it is.

```bash
LK_REF='livekit/livekit-server:v1.13.9@sha256:d0c04791bf63ca8dcea123571827d56ba9504bd57c8d5de60ee03b5408cc3154'
docker pull "$LK_REF"
docker image inspect "$LK_REF" --format 'Id={{.Id}} RepoDigests={{json .RepoDigests}}'
#    RepoDigests must contain sha256:d0c04791... — the multi-arch index digest
#    published by Docker Hub for v1.13.9 (recorded 2026-10-07, checked
#    2026-12-12). If the pull fails or the digest differs: STOP, do not
#    deploy — the tag was re-pushed or the image was removed.

docker run --rm "$LK_REF" --version
#    expect: livekit-server version 1.13.9

# strict YAML validation of livekit.yaml without starting the server, plus the
# authoritative port list the config produces:
docker run --rm -e LIVEKIT_CONFIG="$(cat deploy/calls/livekit.yaml)" "$LK_REF" ports
#    expected output exactly:
#      TCP Ports
#      7880 - HTTP service
#      7881 - ICE/TCP
#      UDP Ports
#      50000-50039 - ICE/UDP range
#      3478 - TURN/UDP
#    (TURN relay sockets 50040-50054 are not listed by `ports`; they are
#     published 1:1 in docker-compose.yml and are required for TURN to work)
#
#    If this fails with "could not determine node ip" (outbound STUN blocked
#    from the throwaway container), the port summary does not depend on the IP;
#    rerun the check with discovery disabled for this one command:
#      docker run --rm -e LIVEKIT_RTC_USE_EXTERNAL_IP=false \
#        -e LIVEKIT_CONFIG="$(cat deploy/calls/livekit.yaml)" "$LK_REF" ports
```

If the `ports` command fails with `field ... not found in type config...`, the
config file and image version disagree: STOP, do not start the container.

## 9. Phase 5 — start the media plane and verify its shape

```bash
cd /opt/nexus/repo
LK='docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml'

$LK up -d
$LK ps                     # expect one livekit container, State running (healthy after start_period)

# logs: expect "starting LiveKit server", "Starting TURN server", the detected
# node IP; expect NO "egress"/"recording"/"ingress" lines (those services are
# not part of this deployment) and no panic/fatal
$LK logs --tail=120 livekit

# health: the container healthcheck and the authoritative host curl
for i in $(seq 1 30); do
  H=$(docker inspect -f '{{.State.Health.Status}}' nexus-calls-livekit-1 2>/dev/null || true)
  [ "$H" = healthy ] && break; sleep 2
done; echo "health=$H"      # expect healthy

curl -sS --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/livekit/"; echo
#    expect: OK   (LiveKit GET / health; it answers 406 "Not Ready" for a few
#    seconds right after start, which is why the healthcheck has start_period)

# resource/limit evidence — exact expected values:
docker inspect nexus-calls-livekit-1 --format \
  'NanoCpus={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}} Reservation={{.HostConfig.MemoryReservation}} PidsLimit={{.HostConfig.PidsLimit}} LogDriver={{.HostConfig.LogConfig.Type}} LogOpts={{json .HostConfig.LogConfig.Config}} Restart={{.HostConfig.RestartPolicy.Name}} SecurityOpt={{json .HostConfig.SecurityOpt}}'
#    expect NanoCpus=1000000000  (1 CPU)
#           Memory=1610612736    (1536 MiB = 1.5 GB)
#           Reservation=536870912 (512 MiB)
#           PidsLimit=512
#           LogDriver=json-file  LogOpts={"max-file":"3","max-size":"10m"}
#           Restart=unless-stopped  SecurityOpt=["no-new-privileges:true"]
#    `deploy.resources` is honoured by Compose v2; the same numbers appear in
#    `docker stats` below.

docker stats --no-stream nexus-calls-livekit-1    # RAM far below the 1.5 GB cap when idle

# published ports: 7881/tcp, 3478/udp, 50000-50054/udp; 7880/tcp must be ABSENT
docker port nexus-calls-livekit-1

# no media persistence: only the read-only config bind mount, no volumes
docker inspect nexus-calls-livekit-1 --format '{{json .Mounts}}'

# no recording/egress/ingress anywhere
$LK config --services                                  # only: livekit
docker ps -a --format '{{.Names}}' | grep -Ei 'egress|ingress|recorder' || echo 'no egress/ingress containers'
grep -nE '^\s*(egress|ingress|recording|redis|webhook|prometheus):' deploy/calls/livekit.yaml || echo 'no recording/egress/ingress/redis/webhook keys'

# network membership: livekit joined the EXISTING network, existing containers untouched
docker network inspect nexus_default --format '{{range .Containers}}{{.Name}} {{end}}'
docker inspect nexus-api-1     --format '{{.State.StartedAt}}'   # unchanged vs $BACKUP/api-started.before
docker inspect nexus-caddy-1   --format '{{.State.StartedAt}}'   # unchanged vs $BACKUP/caddy-started.before
docker inspect nexus-postgres-1 --format '{{.State.StartedAt}}'  # unchanged vs $BACKUP/pg-started.before

# docker userland-proxy footprint: publishing the full 50000-60000 range would
# spawn ~10k processes; with the narrow ranges expect about +57 (up to +114 if
# Docker's IPv6 bridge is enabled). If this is in the thousands, run
# `$LK down` immediately and re-check what was deployed.
pgrep -c docker-proxy 2>/dev/null || echo 0
```

Rollback for this phase: `$LK down` — stops/removes only `nexus-calls` and
removes its published ports; the `nexus` project is not touched. Then verify
`docker ps` still shows the three original containers running.

## 10. Phase 6 — fresh DB dump and migrations (order matters)

Only the one-shot `migrate` service touches the database; PostgreSQL is not
restarted. Back up immediately before migrating (the Phase 0 dump is the
long-term rollback; this one minimises the data-loss window in the unlikely
event of a failed migration).

```bash
cd /opt/nexus/repo
DC='docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml'

# 10a. fresh verified dump (online, no downtime)
bash deploy/scripts/backup.sh | tee "$BACKUP/db-backup-pre-migrate.log"
#     expect "ok /var/backups/nexus/nexus-<TS>.dump <size>"

# 10b. record the current schema, and compute the exact pending list from the
#      release checkout (goose applies numerically ascending: 0017, 0018, 0019,
#      0020_calls.sql, then 0021_push.sql; if the live schema is behind, earlier
#      migrations from the same release apply first — expected and additive)
docker exec nexus-postgres-1 psql -U nexus -d nexus -Atc \
  "SELECT max(version_id) FROM goose_db_version WHERE is_applied;" | tee "$BACKUP/goose-version.before-migrate"
python3 - <<'PY' | tee "$BACKUP/pending-migrations.txt"
import os, re, subprocess
out = subprocess.check_output(["docker", "exec", "nexus-postgres-1", "psql", "-U", "nexus",
                               "-d", "nexus", "-Atc",
                               "SELECT version_id FROM goose_db_version WHERE is_applied"])
applied = sorted(int(x) for x in out.decode().split())
repo = {}
for name in os.listdir("/opt/nexus/repo/migrations"):
    m = re.match(r"^(\d+)_.*\.sql$", name)
    if m:
        repo[int(m.group(1))] = name
print("applied:", applied)
print("pending:", [repo[v] for v in sorted(repo) if v not in applied])
PY
# expected on a schema at version 19: pending: 0020_calls.sql, 0021_push.sql
# expected on a schema at 16:           pending also lists 0017..0019 first

# 10c. build the NEW migrate image first (migrations ship inside the image:
#      the old image does not contain 0020/0021), then run it once
DEPLOY_SHA=$(git rev-parse --short HEAD)
$DC build --build-arg VERSION="$DEPLOY_SHA" migrate api
#     (first build compiles the Go binary: minutes and a RAM spike on 2 vCPU;
#      watch `free -m` — this is done before any call is possible)
for img in nexus-api nexus-migrate; do
  docker image inspect "$img" --format "$img {{.Id}} {{.Created}}"
done | tee "$BACKUP/images.built.txt"
$DC images migrate api

$DC run --rm -T --no-deps migrate
#     goose prints each applied migration. Expect the applied versions 20 and 21
#     to appear in this order (goose may print them zero-padded / with a timing
#     column):
#       OK   0020_calls.sql
#       OK   0021_push.sql
#     (plus any earlier pending migration first). Exit code 0 is required.

# 10d. verify the schema
docker exec nexus-postgres-1 psql -U nexus -d nexus -Atc \
  "SELECT max(version_id) FROM goose_db_version WHERE is_applied;"          # expect 21
docker exec nexus-postgres-1 psql -U nexus -d nexus -Atc \
  "SELECT id||':'||version_id||':'||is_applied FROM goose_db_version ORDER BY id DESC LIMIT 4;"
#     expect the newest rows to be 20:t and 21:t (applied)
docker exec nexus-postgres-1 psql -U nexus -d nexus -Atc \
  "SELECT to_regclass('public.calls') IS NOT NULL, to_regclass('public.call_participants') IS NOT NULL, to_regclass('public.push_notifications') IS NOT NULL, to_regclass('public.push_voip_tokens') IS NOT NULL;"
#     expect: t|t|t|t
```

Migrations are additive (new tables/indexes/columns only); no existing row is
rewritten. If `run` fails, goose stops at the failing migration, its transaction
rolls back, and the API has NOT been recreated yet — the old API keeps serving.
Do not "fix and re-run" without reading the error; restoring is only needed if
the schema was corrupted (see §14.3).

Rollback for this phase: none required — the schema is a superset used by the
new API and ignored by the old one. Do not run `goose down` in production.

## 11. Phase 7 — recreate only the `api` container with the new image

Prerequisite: Phase 6 built `nexus-api` from the release commit and the media
plane is healthy. The API was already recreated **without** LiveKit keys before
(not in this runbook), so this is the moment calls become possible. Downside:
~2–5 s of API downtime; websockets reconnect; no calls can be in flight because
the old API answered 503.

```bash
cd /opt/nexus/repo
DC='docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml'

# 11a. recreate ONLY api: --no-deps skips migrate/postgres/caddy,
#      --no-build uses the image built in Phase 6, --force-recreate makes the
#      environment change take effect even if Compose thinks nothing changed
$DC up -d --no-deps --no-build --force-recreate api

# 11b. state + logs; the running container must use the just-built image
docker inspect nexus-api-1 --format 'status={{.State.Status}} restarts={{.RestartCount}} image={{.Image}}'
NEW_IMG=$(docker image inspect nexus-api --format '{{.Id}}')
[ "$(docker inspect -f '{{.Image}}' nexus-api-1)" = "$NEW_IMG" ] && echo "api runs the newly built image"
docker logs --tail=80 nexus-api-1 2>&1 | grep -Ei 'panic|fatal|error' || echo 'no panic/fatal/error lines'

# 11c. the three variables reached the container (names only; never print values)
docker inspect nexus-api-1 --format '{{range .Config.Env}}{{println .}}{{end}}' \
  | grep -oE '^NEXUS_LIVEKIT_(API_KEY|API_SECRET|URL)' | sort -u
#     expect exactly: NEXUS_LIVEKIT_API_KEY / NEXUS_LIVEKIT_API_SECRET / NEXUS_LIVEKIT_URL

# 11d. API is healthy and the call routes now exist (401 = route present and
#      auth enforced, NOT 404 as recorded before the deploy)
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'healthz:    %{http_code}\n' "https://$DOMAIN/healthz"
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'call route: %{http_code}\n' \
  -X POST -H 'Content-Type: application/json' -d '{}' \
  "https://$DOMAIN/v1/chats/00000000000000000000000000/calls"
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'call history: %{http_code}\n' \
  "https://$DOMAIN/v1/calls/history"
#     expected: healthz 200, call route 401, call history 401
#     (before the deploy the call route baseline was 404 — see Phase 0)

# 11e. caddy/postgres were not touched by this recreate
docker inspect nexus-caddy-1    --format '{{.State.StartedAt}}'   # unchanged
docker inspect nexus-postgres-1 --format '{{.State.StartedAt}}'   # unchanged
```

If the new API exits/restarts, roll back immediately (§14.1 step 1): the old image is
already tagged `nexus-api:pre-calls-$TS`.

## 12. Verification

Run these in the same shell session as Phases 5–7 so `$DOMAIN`, `$BACKUP`, `$DC`
and `$LK` exist; after a reconnect re-derive them from
`/opt/nexus/.env` and `/var/backups/nexus/calls-deploy-*`.

Run §12.1–§12.5 before declaring success. The operator-key checks (§12.2) need
no app account; §12.4 is the real media acceptance test and needs two devices.

### 12.1 Routing and transport curls (host; no app needed)

Set `$DOMAIN` from `/opt/nexus/.env` (or `nexus.valhalla.zoomix-one.ru`). Using
`--resolve` makes the check independent of hairpin NAT: it still goes through
the real Caddy TLS listener on the host.

```bash
R="--resolve $DOMAIN:443:127.0.0.1"

curl -sS $R -o /dev/null -w 'healthz:              %{http_code}\n' "https://$DOMAIN/healthz"
curl -sS $R -o /dev/null -w 'site root:            %{http_code}\n' "https://$DOMAIN/"
curl -sS $R             -w ' <- livekit health\n'  "https://$DOMAIN/livekit/"
curl -sS $R -o /dev/null -w 'livekit non-WS rtc:   %{http_code}\n' "https://$DOMAIN/livekit/rtc"
curl -sS $R -o /dev/null -w 'livekit validate:     %{http_code}\n' "https://$DOMAIN/livekit/rtc/validate"
```

Expected:

| Probe | Expected | Meaning |
|---|---|---|
| `GET /healthz` | 200 | API alive |
| `GET /` | 200 | site still served (route did not steal the host) |
| `GET /livekit/` | 200, body `OK` | Caddy → LiveKit over the docker network, LiveKit healthy |
| `GET /livekit/rtc` (no upgrade) | 404 | the request reached LiveKit (LiveKit answers 404 to non-WebSocket `/rtc`) |
| `GET /livekit/rtc/validate` (no token) | 401 | LiveKit auth middleware enforced through the TLS path |

Outside-in (from the operator's laptop, not the VPS) — proves DNS/TLS/ports and
the public path:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://nexus.valhalla.zoomix-one.ru/livekit/   # 200
curl -sS https://nexus.valhalla.zoomix-one.ru/livekit/                                     # OK
```

### 12.2 Token/room check with an operator-minted token

This proves, in one shot: the key/secret in `/opt/nexus/.env` are the pair
LiveKit loaded, the `/livekit` path works end to end, and a room is created and
listed by the SFU. It uses the operator's own key (the same approach the
backend uses in `internal/mvp/call_tokens.go`) with a 120 s lifetime.

```bash
# a) small helper: signs a LiveKit access token (HS256 JWT, same claim shape
#    as the NEXUS API). It reads the pair from the environment and prints only
#    the token; it is not part of the repository.
cat > /root/lk-ops-token.py <<'PY'
#!/usr/bin/env python3
"""Mint a short-lived LiveKit access token for operator checks.

Usage: lk-ops-token.py '<video-grant-json>' [ttl_seconds]
Reads LK_KEY / LK_SECRET from the environment, prints only the JWT.
"""
import base64, hashlib, hmac, json, os, sys, time

def b64(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()

key, secret = os.environ["LK_KEY"], os.environ["LK_SECRET"]
grants = json.loads(sys.argv[1])
ttl = int(sys.argv[2]) if len(sys.argv) > 2 else 120
now = int(time.time())
claims = {"iss": key, "sub": "ops-check", "iat": now, "nbf": now - 5,
          "exp": now + ttl, "video": grants}
header = {"alg": "HS256", "typ": "JWT"}
signing = (b64(json.dumps(header, separators=(",", ":")).encode()) + "." +
           b64(json.dumps(claims, separators=(",", ":")).encode()))
sig = b64(hmac.new(secret.encode(), signing.encode(), hashlib.sha256).digest())
print(signing + "." + sig)
PY
chmod 700 /root/lk-ops-token.py

# b) read the pair from the env file without printing it
LK_KEY=$(sed -n 's/^NEXUS_LIVEKIT_API_KEY=//p' /opt/nexus/.env)
LK_SECRET=$(sed -n 's/^NEXUS_LIVEKIT_API_SECRET=//p' /opt/nexus/.env)
[ -n "$LK_KEY" ] && [ -n "$LK_SECRET" ] || { echo "STOP: keys missing"; exit 1; }
R="--resolve $DOMAIN:443:127.0.0.1"
OPS_ROOM="ops-check-$(date +%s)"

# c) token is accepted by LiveKit through Caddy/TLS -> 200 "success"
JOIN=$(LK_KEY="$LK_KEY" LK_SECRET="$LK_SECRET" python3 /root/lk-ops-token.py \
  "{\"roomJoin\":true,\"room\":\"$OPS_ROOM\",\"canPublish\":true,\"canSubscribe\":true}" 120)
curl -sS $R -o /dev/null -w 'join token validate: %{http_code}\n' \
  "https://$DOMAIN/livekit/rtc/validate?access_token=$JOIN"
#    expect 200 (the v0 validate endpoint answers with the body "success")
curl -sS $R -o /dev/null -w 'garbage token:       %{http_code}\n' \
  "https://$DOMAIN/livekit/rtc/validate?access_token=not-a-jwt"
#    expect 401 (auth is enforced, the route does not fail open)

# d) open a real signalling WebSocket and drop it after 3 s: LiveKit validates
#    the token, creates the participant and the room BEFORE the upgrade
curl -sS -i -N --http1.1 --max-time 3 $R \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H "Sec-WebSocket-Key: $(openssl rand -base64 16)" \
  "https://$DOMAIN/livekit/rtc?access_token=$JOIN" | head -3
#    expect the status line: HTTP/1.1 101 Switching Protocols

# e) room check: a short-lived roomList token sees the room the API/WS created
LIST=$(LK_KEY="$LK_KEY" LK_SECRET="$LK_SECRET" python3 /root/lk-ops-token.py '{"roomList":true}' 120)
curl -sS $R -X POST "https://$DOMAIN/livekit/twirp/livekit.RoomService/ListRooms" \
  -H "Authorization: Bearer $LIST" -H 'Content-Type: application/json' -d '{}'
#    expect JSON containing: "name":"ops-check-<ts>"  (numParticipants is 0 or 1
#    depending on timing). Room disappears by itself after room.empty_timeout=60s.

# f) optional immediate cleanup (roomAdmin for that room)
ADMIN=$(LK_KEY="$LK_KEY" LK_SECRET="$LK_SECRET" python3 /root/lk-ops-token.py \
  "{\"roomAdmin\":true,\"room\":\"$OPS_ROOM\"}" 120)
curl -sS $R -X POST "https://$DOMAIN/livekit/twirp/livekit.RoomService/DeleteRoom" \
  -H "Authorization: Bearer $ADMIN" -H 'Content-Type: application/json' \
  -d "{\"room\":\"$OPS_ROOM\"}"
```

Interpretation: a 200 from (c) proves the secret in `.env` is the secret LiveKit
loaded (any mismatch is a 401 `invalid API key`/`signature`); 401 from (d)'s
sibling probe proves auth is not bypassed; (d)+(e) prove the media plane can
create and list a room through the public TLS path. Delete `/root/lk-ops-token.py`
after the deploy if the host must not retain an operator signing helper (it
contains no secret itself).

### 12.3 NEXUS API token claims (needs one captured token)

The API returns `livekit.url/token/room/identity/expires_at` only in an
authenticated call response (device or proxy capture). When you have one token,
decode it and check the contract from `internal/mvp/call_tokens.go`:

```bash
TOKEN='<paste livekit.token from POST /v1/chats/{id}/calls or /accept>'
python3 - "$TOKEN" <<'PY'
import base64, json, sys
h, p, _ = sys.argv[1].split(".")
def dec(part):
    part += "=" * (-len(part) % 4)
    return json.loads(base64.urlsafe_b64decode(part))
print("header:", json.dumps(dec(h)))
print("claims:", json.dumps(dec(p), indent=2))
PY
```

Expected: `header.alg=HS256`; `claims.iss` equals `NEXUS_LIVEKIT_API_KEY` in
`/opt/nexus/.env`; `claims.sub` equals the calling device id; `claims.video.room`
equals the `calls.id` (ULID) of that call; `video.roomJoin/canPublish/
canSubscribe` all true; `claims.exp - claims.iat = 600`; `livekit.url` equals
`NEXUS_LIVEKIT_URL` (`wss://<domain>/livekit`). Compare `iss` without printing
the secret:

```bash
[ "$(python3 - "$TOKEN" <<'PY'
import base64, json, sys
p = sys.argv[1].split(".")[1]; p += "=" * (-len(p) % 4)
print(json.loads(base64.urlsafe_b64decode(p))["iss"])
PY
)" = "$(sed -n 's/^NEXUS_LIVEKIT_API_KEY=//p' /opt/nexus/.env)" ] && echo "iss matches API key"
```

### 12.4 Real two-device acceptance call (required before alpha)

1. Put two phones with test accounts on **different** networks (e.g. mobile data
   + home Wi-Fi); both apps must be builds that show calls. They need a direct
   chat between them (no group calls: the backend refuses with
   `409 calls_not_supported`).
2. A calls B, B accepts, talk for 60 s, toggle camera, hang up.
3. During the call, collect the evidence on the host:

```bash
# call history row (metadata only — no media columns exist)
docker exec nexus-postgres-1 psql -U nexus -d nexus -c \
  "SELECT id, status, kind, started_at, answered_at, ended_at, end_reason FROM calls ORDER BY created_at DESC LIMIT 3;"

# the LiveKit room name must equal the calls.id that is active; participants=2
LIST=$(LK_KEY="$LK_KEY" LK_SECRET="$LK_SECRET" python3 /root/lk-ops-token.py '{"roomList":true}' 120)
curl -sS $R -X POST "https://$DOMAIN/livekit/twirp/livekit.RoomService/ListRooms" \
  -H "Authorization: Bearer $LIST" -H 'Content-Type: application/json' -d '{}'

# media never touches the disk, and no recording/egress service exists
docker inspect nexus-calls-livekit-1 --format '{{json .Mounts}}'   # config bind only
docker volume ls --filter name=nexus-calls --format '{{.Name}}'     # empty
$LK logs --since 10m livekit | grep -Ei 'egress|recording|ingress' || echo 'no recording/egress lines'
```

4. After the call: `calls.status` becomes `ended` with `end_reason`, and the
   room disappears. Reject/cancel/missed/busy paths can be spot-checked the same
   way (status `declined`/`ended:canceled`/`missed:timeout`/`busy`).
5. Weak-network pass: put one phone behind a VPN/network that blocks UDP and
   repeat, then confirm the ICE/TCP or TURN path was used (LiveKit log lines
   for the participant connection; if media still works, the fallbacks work).

If the call rings but no audio: §18 troubleshooting. Do not declare success
until a real two-device call has carried audio and video.

### 12.5 Host health after deploy

```bash
free -m; df -h /; uptime
docker stats --no-stream                       # livekit under 1 CPU / 1.5 GB
pgrep -c docker-proxy 2>/dev/null || echo 0    # ~+57 vs Phase 0 baseline
docker ps --format 'table {{.Names}}\t{{.Status}}'   # 4 containers; original 3 uptimes unchanged except api
```

## 13. Re-deploying / updating later

- Media plane only: edit files, `docker compose ... -f deploy/calls/docker-compose.yml up -d`.
- API only: `git checkout --detach origin/release-alpha` (clean tree), then
  `DC build --build-arg VERSION="$(git rev-parse --short HEAD)" migrate api`,
  check pending migrations, `$DC run --rm -T --no-deps migrate`,
  `$DC up -d --no-deps --no-build --force-recreate api`.
- LiveKit upgrade: review the release, change BOTH tag and digest in
  `deploy/calls/docker-compose.yml`, re-run Phases 4–5 and the §12.2 checks.
- The `nexus` project (postgres/caddy) is still never recreated by this
  procedure; Caddy changes are always stdin reloads.

## 14. Rollback

Order matters: restore the **API first** (it answers `503 livekit_unavailable`,
which is honest), then remove the media plane, firewall rules and Caddy route.
The block below derives the backup directory from Phase 0; verify it picked the
intended one (`echo "$BACKUP"`).

### 14.1 Full rollback (all phases)

```bash
cd /opt/nexus/repo
DC='docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml'
LK='docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml'
BACKUP=$(ls -d /var/backups/nexus/calls-deploy-* | tail -1)
TS=${BACKUP##*/calls-deploy-}
DOMAIN=$(sed -n 's/^NEXUS_DOMAIN=//p' /opt/nexus/.env)
echo "$BACKUP"

# 1. API back to the exact pre-deploy image (old image is still on disk and was
#    tagged in Phase 0). Calls then answer 503 livekit_unavailable.
docker tag "nexus-api:pre-calls-$TS" nexus-api
$DC up -d --no-deps --no-build --force-recreate api
$DC ps api
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'healthz: %{http_code}\n' "https://$DOMAIN/healthz"   # 200

# 2. media plane off; removes its published ports, does not touch nexus-* services
$LK down

# 3. firewall back to the pre-deploy policy
ufw delete allow 50000:60000/udp
ufw delete allow 3478/udp
ufw delete allow 7881/tcp
ufw status numbered

# 4. Caddy route removed, still WITHOUT a restart: restore the config snapshot
#    saved in Phase 0 (JSON from Caddy's own autosave), then the text fallback.
$DC exec -T caddy caddy validate --config - < "$BACKUP/caddy-autosave.before.json"
$DC exec -T caddy caddy reload   --config - < "$BACKUP/caddy-autosave.before.json"

# 4b. also put the host checkout back, so a later container recreate (host
#     reboot, manual `up -d`) does not resurrect the new Caddyfile/API compose
#     from the working tree:
git checkout --detach "$(cat "$BACKUP/pre-deploy-head.txt")"
git status --porcelain   # empty

# 5. verify the rollback
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'site:    %{http_code}\n' "https://$DOMAIN/"          # 200
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'healthz: %{http_code}\n' "https://$DOMAIN/healthz"  # 200
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'livekit: %{http_code}\n' "https://$DOMAIN/livekit/" # 404 (route gone)
curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w 'call route: %{http_code}\n' \
  -X POST -H 'Content-Type: application/json' -d '{}' \
  "https://$DOMAIN/v1/chats/00000000000000000000000000/calls"                                                  # 404 (old image)
docker ps --format '{{.Names}}' | grep -c livekit || echo 'no livekit container'
docker inspect nexus-caddy-1 --format '{{.State.StartedAt}}'   # unchanged since Phase 0
```

Database: **leave it migrated**. `0020_calls`/`0021_push` (and any earlier
pending migrations) are additive; the old API image ignores the new tables and
columns. Restoring the dump is an emergency procedure only (§14.3) and would
discard every message/call written since the dump.

Keys: the three `NEXUS_LIVEKIT_*` lines can stay in `/opt/nexus/.env` — the old
API ignores them. If they must be removed, delete the lines, `chmod 600`, and
recreate `api` again (`$DC up -d --no-deps --no-build --force-recreate api`).
Do not delete them while a future re-deploy is expected (rotation semantics
apply, §15).

### 14.2 Partial rollbacks during the runbook

| Stopped at | Rollback |
|---|---|
| Phase 0 | nothing changed; keep the backups |
| Phase 1 (keys) | restore `$BACKUP/nexus.env` over `/opt/nexus/.env`, `chmod 600` (only if API was not recreated with keys yet) |
| Phase 1 (checkout) | `git checkout --detach "$(cat "$BACKUP/pre-deploy-head.txt")"` |
| Phase 2 (Caddy) | `$DC exec -T caddy caddy reload --config - < "$BACKUP/caddy-autosave.before.json"` (fallback: `--adapter caddyfile < "$BACKUP/Caddyfile"`) |
| Phase 3 (UFW) | the three `ufw delete` lines above |
| Phase 4/5 (image/container) | `$LK down` (nothing else changed) |
| Phase 6 (build) | nothing to roll back: the running API container still uses the old image; the `nexus-api` tag now points to the new build, the old image is tagged `nexus-api:pre-calls-$TS` |
| Phase 6 (migrate) | leave schema; API is still old and healthy |
| Phase 7 (api recreate) | restore tag + recreate as in §14.1 step 1 |
| Verification (§12) fails | §14.1 full rollback |

### 14.3 Emergency DB restore (data loss; last resort)

Only if the database is corrupted (restore = everything written after the dump
is lost). This stops the API (planned) but does NOT restart PostgreSQL:

```bash
BACKUP=$(ls -d /var/backups/nexus/calls-deploy-* | tail -1)
DC='docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml'
DUMP=$(ls -t /var/backups/nexus/nexus-*.dump | head -1)
echo "restoring $DUMP"   # confirm it is the pre-migration dump
$DC stop api
docker exec -i nexus-postgres-1 pg_restore -U nexus -d nexus --clean --if-exists < "$DUMP"
$DC start api
```

Then re-run §12.1 health checks. This also restores the old schema version, so a
future deploy re-applies the migrations.

## 15. Key rotation / leak response

Tokens live at most 10 minutes, so rotating the pair invalidates outstanding
join tokens within that window, and a live call's media connection survives
until it ends (LiveKit keeps established connections). Rotation requires both
sides to switch together:

```bash
# 1. generate a new pair (same procedure as §1); keep the old pair in .env
#    until step 3 swaps BOTH sides, so the media plane is never half-rotated
umask 077
docker run --rm livekit/livekit-server:v1.13.9 generate-keys > /root/.lk-keys.rotate
NEW_KEY=$(sed -n 's/^API Key: *//p' /root/.lk-keys.rotate)
NEW_SECRET=$(sed -n 's/^API Secret: *//p' /root/.lk-keys.rotate)
cp -p /opt/nexus/.env "/var/backups/nexus/nexus.env.pre-rotate-$(date -u +%Y%m%dT%H%M%SZ)"

# 2. replace the two secret values in /opt/nexus/.env (keep NEXUS_LIVEKIT_URL)
sed -i.bak "s|^NEXUS_LIVEKIT_API_KEY=.*|NEXUS_LIVEKIT_API_KEY=$NEW_KEY|; \
            s|^NEXUS_LIVEKIT_API_SECRET=.*|NEXUS_LIVEKIT_API_SECRET=$NEW_SECRET|" /opt/nexus/.env
chmod 600 /opt/nexus/.env; shred -u /opt/nexus/.env.bak 2>/dev/null || rm -f /opt/nexus/.env.bak
shred -u /root/.lk-keys.rotate

# 3. media plane picks up the new pair, then API is recreated to sign with it
cd /opt/nexus/repo
docker compose --env-file /opt/nexus/.env -f deploy/calls/docker-compose.yml up -d --force-recreate
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml \
  up -d --no-deps --no-build --force-recreate api

# 4. re-run §12.1 and §12.2 (token must validate with the NEW pair)
```

Treat a leaked secret as "media plane credentials compromised": rotate as above,
review `nexus-calls` logs for unexpected rooms, and remember media is never
recorded, so exposure is limited to live calls.

## 16. Risks and mitigations (read before executing)

| # | Risk | Impact | Mitigation / decision |
|---|---|---|---|
| R1 | **Docker userland proxy scales per published port.** Publishing the documented `50000-60000/udp` range would spawn ~10 000 `docker-proxy` processes and exhaust the 3.9 GB host. | Host OOM, API/postgres death | Publish only `50000-50039` (ICE) + `50040-50054` (TURN relay) — ~57 extra processes. `pgrep -c docker-proxy` is a Phase 5 check. The proper long-term fix (`"userland-proxy": false` in `/etc/docker/daemon.json`) requires a **Docker daemon restart = restarting every container**, explicitly out of scope for this runbook; plan it separately. |
| R2 | **TURN relay ports must be published.** LiveKit's embedded TURN advertises `<public-ip>:<relay-port>`; if the relay range is not published, allocation succeeds but relayed media is silently dropped. | Calls fail on restrictive NATs | `turn.relay_range_start/end = 50040-50054` is inside both the published range and the UFW range. Never change one file without the other. |
| R3 | **Caddy single-file bind mount can be stale.** `git checkout` replaces `deploy/docker/Caddyfile` by rename; the running container may keep the old inode. A plain `caddy reload` would then re-apply the OLD file. | `/livekit` route silently missing | Always reload with `--config -` from stdin (Phase 2 / §14). Fallback if stdin reload is unsupported: recreate only caddy (see `Caddyfile.snippet`). |
| R4 | **API is a single container.** Recreating it is a 2–5 s outage; in-flight REST calls fail, websockets reconnect. | Brief unavailability | Deployment order guarantees no calls are possible yet; run in a low-traffic window (§3). No in-flight calls exist because calls only start after Phase 7. |
| R5 | **Image build on 2 vCPU / 3.9 GB.** `go build` inside Docker spikes CPU/RAM and can slow the API. | API latency during Phase 6; possible OOM if something else is big | Do it before the media plane is used, watch `free -m`, keep 2 GB swap, never rebuild while calls are active. Disk cost: a few GB (33 GB free at audit; recheck). |
| R6 | **Migration failure.** A future migration could fail mid-way. | Deploy stalls | Goose SQL migrations run in a transaction and stop on error; the API is not recreated until migration succeeds, so the old API keeps serving. Fresh verified dump before migrating (§10). |
| R7 | **Public IP discovery.** `rtc.use_external_ip: true` needs outbound STUN and a self-ping to the discovered address at startup; wrong NAT mapping advertises unreachable media addresses. | Media connects only via fallbacks or not at all; container may exit on startup | Startup fails loudly if the node IP cannot be resolved/validated (Phase 5 log check). Try `rtc.skip_external_ip_validation: true` first; if discovery itself fails use `rtc.use_external_ip: false` + `rtc.node_ip: 85.198.71.15`, then restart only `nexus-calls`. |
| R8 | **Pinned tag can be re-pushed.** `v1.13.9` could be repointed upstream. | Supply-chain risk | Compose pins tag **and** index digest; a changed upstream makes the pull fail. `docker pull` + digest check in Phase 4. |
| R9 | **UFW does not fully control Docker-published ports.** Docker inserts its own DNAT rules; a `ufw delete` alone does not close media if the container is running. | Firewall false sense of safety | The authoritative close is `nexus-calls down` (§14.1 step 2) before/with the UFW delete. UFW rules stay as declared policy and for host services. |
| R10 | **Narrow ICE range exhaustion.** 40 ICE UDP ports ≈ 10 concurrent 1:1 calls; more concurrent joins can fail to allocate media ports. | New calls fail to connect under abnormal load | Alpha capacity is 1–2 video calls / ~4–6 audio calls; the range is already ~5× above that. Widen range + compose ports + UFW together only after a load test. |
| R11 | **Secrets in process env.** `docker inspect` exposes env values to root; `.env` sits on the same host. | Media-plane credentials readable by host root | Same trust level as the DB password (pre-existing model). `.env` mode 0600; never paste secrets into logs/chat/CI; rotate on leak (§15). |
| R12 | **LiveKit API surface is proxied publicly** under `/livekit/*` (Twirp RoomService, `/rtc`, `/agent`). | Attack surface if the API secret leaks | All LiveKit HTTP APIs require a JWT signed with the secret; `7880` itself is unpublished. No egress/ingress workers exist, so recording cannot be started even with a room-admin token. Keep the secret confidential. |
| R13 | **Container runs as root** (LiveKit image has no `USER`), `no-new-privileges` only. | A compromised SFU process has root inside its container | Accepted for the closed alpha (same as upstream image default). Future hardening: `user: "65532:65532"` + `read_only: true` after testing; do not add blindly here. |
| R14 | **Healthcheck depends on busybox `wget`** in the Alpine image. | If absent, `docker ps` shows unhealthy but the SFU keeps running (no restart on unhealthy). | Phase 5's host `curl /livekit/` is authoritative; the healthcheck is a convenience. |
| R15 | **Caddy `handle_errors`** rewrites some upstream error responses to the site 404 page. | Error responses for `/livekit` may look like the site's 404 while debugging. | Normal LiveKit statuses (200/401/404) pass through; check `docker logs nexus-caddy-1` and `$LK logs livekit` when diagnosing. |
| R16 | **No HA.** One SFU node; restarting `nexus-calls` drops in-flight media (call metadata remains). | Calls drop on media restart/deploy | Documented alpha limitation; the API ends calls by its own timeout/history logic. |
| R17 | **DB backups stay on the same disk.** | Host loss loses DB + backups | Pre-existing limitation (see `docs/stage5/DEPLOY_VPS.md`); not changed here. |

## 17. Known limitations (accepted for the closed alpha)

- 1:1 only: `room.max_participants: 2` and the backend refuses group chats.
- No TURN/TLS: networks that only allow TLS/443 cannot use TURN. ICE/TCP on 7881
  covers most blocked-UDP networks; a dedicated `turn.` subdomain/cert is future
  work.
- The `/livekit` path lives on the API host because there is no `calls.`
  subdomain/DNS. Adding one later means changing the Caddy block and
  `NEXUS_LIVEKIT_URL` together (clients read the URL from the API, no app
  rebuild).
- Capacity is an engineering estimate until a real two-device load test (§12.4):
  expect ~4–6 concurrent audio calls or 1–2 concurrent 720p video calls safely.
- No recording/egress/ingress and no media persistence by design.
- E2EE is implemented in the crypto core but not wired into the mobile call
  layers; shipped calls are DTLS-SRTP only. Do not label them "E2EE".
- No monitoring: no Prometheus/debug ports are enabled, so observability is
  `docker logs`/`docker stats` only.

## 18. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `https://…/livekit/` → 502/504 | Caddy cannot resolve/reach `livekit:7880` | `$LK ps`; `docker network inspect nexus_default`; confirm the container is on `nexus_default` and Caddy's block says `livekit:7880` (not localhost) |
| `/livekit/` → 404 site page | route not applied (stale bind mount / reload failed) | re-run Phase 2 with `--config -`; `docker logs nexus-caddy-1` |
| `/livekit/` → 406 "Not Ready" | queried within ~5 s of start | wait, `curl` again; healthcheck `start_period` covers it |
| `caddy validate` says `Valid configuration` but reload errors | reload went through admin API of another instance? | keep the *same* container: use the `$DC exec -T caddy ...` form; check `docker logs nexus-caddy-1` |
| `docker compose ... up` for calls fails: `NEXUS_LIVEKIT_API_KEY is required` | keys missing from `/opt/nexus/.env` or wrong `--env-file` | re-run §1/`grep -c '^NEXUS_LIVEKIT_' /opt/nexus/.env` = 3 |
| LiveKit container exit loop; log `could not parse config: field ... not found` | `livekit.yaml` edited with a key the image does not know | restore the file from the release commit; validate with Phase 4 `ports` command |
| LiveKit log `could not determine node ip` | no STUN egress / provider NAT | retry; then set `rtc.skip_external_ip_validation: true` (keeps STUN discovery, skips self-ping); if discovery still fails use `rtc.use_external_ip: false` + `rtc.node_ip: 85.198.71.15`, `$LK up -d --force-recreate` |
| LiveKit log external-IP validation/self-ping failure | NAT does not hairpin the discovered address | set `rtc.skip_external_ip_validation: true` in `livekit.yaml`, `$LK up -d --force-recreate`, then verify a real call |
| LiveKit log `no matching node IP for relay` | TURN enabled but node IP unresolved | same fix as above (TURN relay needs a resolved node IP) |
| Calls ring, tokens returned, but media never connects | media ports / advertised address wrong | `docker port nexus-calls-livekit-1`; UFW/cloud firewall; check LiveKit log for `rtc.portICERange`/node IP; test with one client on mobile data |
| Media works only with UDP blocked → nothing | TURN relay ports not published or UFW closed | confirm `50040-50054/udp` published 1:1 and inside the UFW range (R2) |
| `POST /v1/chats/{id}/calls` → `503 livekit_unavailable` | API was not recreated with the three env vars (or one is empty) | §11c env-name check; `$DC up -d --no-deps --no-build --force-recreate api` |
| `401` on `/rtc/validate` with a token minted from `/opt/nexus/.env` | API and LiveKit have different secrets, or LiveKit was not recreated after §1 | `$LK up -d --force-recreate`; re-check first 8 chars of key are identical in both envs (`docker inspect nexus-api-1` env names only) |
| `pgrep -c docker-proxy` in the thousands | wrong compose deployed (full port range) | `$LK down` immediately; redeploy from `origin/release-alpha` |
| API exits after recreate | bad image build / migration mismatch | §14.1 step 1 (restore `nexus-api:pre-calls-<TS>` + recreate); inspect `docker logs nexus-api-1` |
| Caddy container recreated accidentally | someone ran `up -d --build` or `force-recreate caddy` | HTTPS might blip ~1–2 s; certs are in the `caddy_data` volume, no re-issuance. Bring it back with the normal `$DC up -d` and re-check §12.1; avoid in future |

## 19. Success checklist

- [ ] Phase 0: backups recorded, DB dump verified `ok`, old API image tagged
      `nexus-api:pre-calls-<TS>`.
- [ ] `/opt/nexus/.env` has exactly 3 `NEXUS_LIVEKIT_*` lines (0600).
- [ ] Host checkout is detached at the release SHA and clean.
- [ ] Caddy `/livekit` route applied via stdin reload; caddy **not** restarted.
- [ ] UFW shows 7881/tcp, 3478/udp, 50000-60000/udp.
- [ ] LiveKit v1.13.9 pulled by tag+digest, version/ports validated.
- [ ] `nexus-calls-livekit-1` running/healthy, 1 CPU / 1.5 GB / 512 pids /
      json-file 10 MB × 3, only `livekit.yaml` mounted, no egress/ingress.
- [ ] Fresh DB dump, migrations 0020_calls then 0021_push applied
      (`goose_db_version` max = 21, calls tables exist).
- [ ] `api` recreated from the release image with the three env names; `/healthz`
      200; call route 401 (was 404).
- [ ] §12.1 curls all match, `/livekit/` returns `OK`, token validate 200 /
      garbage token 401, WS upgrade 101, ListRooms shows the ops room.
- [ ] §12.4 real two-device audio+video call succeeded; call row and room name
      match; no media on disk.
- [ ] caddy/postgres container start times unchanged; no unnecessary restarts.
- [ ] Rollback commands (§14) and backups are recorded in the deploy log.

Record the deploy results (timestamp, `$DEPLOY_SHA`, image IDs, dump path,
verification output) in the team's deploy log; do not write secrets there.
