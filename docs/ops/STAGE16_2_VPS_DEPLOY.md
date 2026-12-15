# Stage 16.2 — direct-chat concurrency, API deploy and Docker cache cleanup (production VPS)

Task **task-42**, agent `vps16`. Host `nexus-api` (`85.198.71.15`), domain
`nexus.valhalla.zoomix-one.ru`. Times UTC. No secrets are reproduced here.

**Result: deployed and verified.** Production API now runs commit
`d9881a0c5dfb27577149752b903051bbf00b91cd` from image
`sha256:25f104b536b3a7f11647f1216f9798701abdfd426b6e2889bccef9a88319dada`.
Postgres, Caddy, LiveKit and the one-shot migrate container were not
restarted; no migrations were applied; only Docker build cache was reclaimed
(10.58 GB), plus a no-op dangling-image prune.

---

## 1. Backend changes delivered in this task

The lead committed these four files in `ac09b48`; they are byte-identical in
the deployed `d9881a0` (verified: `git diff ac09b48..d9881a0` changes only
Android/iOS scripts, workflow, `Package.swift` and docs).

| File | Change |
|---|---|
| `internal/mvp/chats_direct_test.go` | Rewrote the `POST /v1/chats/direct` concurrency test: 128 simultaneous requests (64 A→B + 64 B→A) across 4 device sessions per account and 2 independent `Server` instances (own session/trust/abuse services and listeners) on one PostgreSQL database. A test-held `ACCESS EXCLUSIVE` lock on `chats` parks the burst at the critical section and releases it at once, so the per-pair advisory lock is genuinely stressed. Asserts: all 200, one canonical chat id, exactly one direct chat row, exactly two active memberships (distinct, both users), zero orphan `chat_members`, zero direct chats with ≠2 active members, `chat:day` counter = 64 per user. Companion test: fresh accounts get exactly 20 allowed + 10×`429 too_many_attempts` per user under 30 concurrent calls each; counters = 30 and 10 `rate_limited_chat` events per user; blocked pair → `403 blocked` both directions; suspended account → `403 account_blocked`; no stray chat rows. |
| `internal/mvp/health.go` | New `GET /readyz` (200 `{"status":"ready","database":"ok"}` only when the DB ping succeeds within 2 s; 503 `{"status":"not_ready","database":"unreachable","code":"database_unavailable"}` on ping failure; 503 `{"status":"not_ready","database":"not_configured","code":"database_not_configured"}` without a pool; no driver error/detail returned or logged). New `GET /version` (200 `{"version": version.String()}` from `internal/platform/version`). |
| `internal/mvp/health_test.go` | Tests for `/readyz` 200, `/version` body and shape, and both 503 branches (nil pool, closed pool) including "no detail leak". |
| `internal/mvp/server.go` | Registers `GET /readyz` and `GET /version`; no other endpoint changed. |

`internal/mvp/chats.go` required no production change. The existing code
acquires `pg_advisory_xact_lock(hashtextextended(least(a,b) || ':' || greatest(a,b), 0))`
inside the find-or-create transaction, before the SELECT, reuses an existing
chat id, and commits/rolls back before the lock is released.

### Test evidence (local PostgreSQL `127.0.0.1:55432/nexus_poc`)

- `go test ./internal/mvp/... -count=1 -timeout 15m` → **PASS** (exit 0, 49.6 s)
  after the health additions; `go vet ./internal/mvp` clean.
- Focused concurrency/health tests repeated `-count=3` → **PASS**.
- Mutation validation in a throwaway git worktree (production tree untouched):
  - pair advisory lock removed → test fails: `concurrent create produced 8 direct chats, want 1`;
  - ordered pair hashed instead of normalized (`A:B` ≠ `B:A`) → test fails: `concurrent create produced 2 direct chats, want 1`.
- Local binary built with injected `VERSION` verified `/healthz` 200,
  `/readyz` 200, `/version` 200 (with local `+<vcs>` suffix; `.dockerignore`
  excludes `.git`, so the Docker image reports the bare VERSION), `/v1/config`
  200 and `/v1/chats` 401.

---

## 2. Pre-deploy audit (read-only, 2026-12-14T21:47Z)

| Check | Result |
|---|---|
| Host | `nexus-api`, Ubuntu 22.04.5 LTS, kernel 5.15.0-204-generic x86_64, up 11 days |
| Resources | 2 vCPU (prior audit), 3911 MB RAM (~3 GB available), disk 39G / 8.0G used / 31G free (21%) |
| Docker | client/server 29.10.1, compose v5.8.1, buildx v0.39.1 |
| `/opt/nexus/repo` | detached `f997c81d003d7e3d62692ac62308309e103aea08`; only untracked `deploy/docker/Caddyfile.bak` and `compose.prod.yml.bak` (Dec 6 pre-calls backups; preserved, never reset/deleted). No tracked local changes. |
| Running API | `nexus-api-1`, image ref `nexus-api`, image id `0332e1f78e03…` (built 2026-12-12 20:31:14Z, started 2026-12-12T20:31:27Z), project `nexus`/service `api`. No `/version` route existed pre-deploy (404), so the running commit was inferred from the checkout at build time (`f997c81`). |
| Other containers | `nexus-migrate-1` exited 0 (started 2026-12-12T20:31:18Z), `nexus-calls-livekit-1` healthy (v1.13.9 pinned digest, started 2026-12-12T20:27:47Z, project `nexus-calls`), `nexus-caddy-1` running (started 2026-12-06T18:29:17Z), `nexus-postgres-1` healthy (started 2026-12-03T18:43:10Z). |
| Pre-deploy probes | `/healthz` 200; `/readyz` 404; `/version` 404; `/v1/config` 200 (`email: smtp`, registration `email_otp`, captcha/attestation off). Same directly on the container IP. |
| PostgreSQL | 17.12, DB `nexus` 13 MB; goose max applied version **21** (22 rows; 0020/0021 applied 2026-12-12); `users=4 chats=17 messages=56 sessions=11`; 1 active backend, 0 lock waiters. |
| LiveKit / Caddy / TLS | LiveKit healthy and `127.0.0.1:7880` → `OK`; Caddy running, config intact; Let's Encrypt cert `notAfter 2027-03-04 14:36:01Z`, serial `0636B5A8…`. |
| Docker disk | `docker system df`: Images 8 (882.7 MB, 13.1 MB reclaimable = unused `alpine:latest`), Containers 5 (4 active), Volumes 4 (108.8 MB, 0 B reclaimable), Build Cache 30 entries / 2.171 GB (2.055 GB reclaimable). |
| Volumes / networks | `nexus_blobs`, `nexus_caddy_config`, `nexus_caddy_data`, `nexus_pgdata`; networks `bridge`, `host`, `none`, `nexus_default`. |
| Logs | API: periodic `dispatcher stats` only; 72 h scan for `panic|fatal|deadlock|ERROR` found no API errors. Caddy logs contain internet scanner noise; LiveKit/Postgres logs healthy. |

---

## 3. Backups (nothing deleted)

| Backup dir (mode 700) | Taken (UTC) | `nexus.dump` (custom `-Fc`) | sha256 | `pg_restore --list` | Old API image rollback tag |
|---|---|---|---|---|---|
| `/opt/nexus/backups/20261214T215339Z` | 2026-12-14 21:53:39Z | 591,960 B | `4bd34a5c…01a786` | OK, 397 TOC / 62 tables | `nexus-api:pre-stage162-20261214T215339Z` |
| `/opt/nexus/backups/20261214T221440Z` | 2026-12-14 22:14:40Z | 591,960 B | `bf09b478…10997fc2` | OK, 397 TOC / 62 tables | `nexus-api:pre-stage162-20261214T221440Z` |
| `/opt/nexus/backups/20261215T002531Z` (GO-time) | 2026-12-15 00:25:31Z | 591,966 B | `fb2a81a4a4177c94886b0f216a96ab83e1700bf74b7411ae32f91d1758d41098` | OK, 397 TOC / 62 tables (412 list lines) | `nexus-api:pre-stage162-20261215T002531Z` |

Each backup contains `nexus.dump`, `nexus.dump.list`, empty `pg_dump.stderr`,
`compose.prod.yml`, `Caddyfile`, `calls-compose.yml`,
`caddy-autosave.before.json` (validated JSON), `nexus.env` (mode 600, never
printed), `metadata.before.txt` (selected inspect fields only; no env values or
container args), `api-image.before.txt`, `BACKUP_INFO.txt`, `SHA256SUMS`.
All three rollback tags resolve to the pre-deploy API image
`sha256:0332e1f78e031f8b007985157241288587b96d184dc652f3df25cf6118082b83`.
Older pre-calls files in `/opt/nexus/backups/` were not touched.

---

## 4. Candidate staging and deploy

Lead's final GO was for `d9881a0c5dfb27577149752b903051bbf00b91cd`
(`fix(test/android): emulator-smoke wait`; backend identical to `ac09b48`).
Earlier candidate images (`ac09b48`, `cc7c80e`, `8dc17cd`, `342a350`) were
built while CI iterated and were never deployed.

- Checkout: fetched origin, `git checkout --detach d9881a0…`; baseline
  `f997c81…`; untracked `*.bak` preserved; `git status --porcelain` shows only
  those two files. Diff baseline → deployed: **no migrations**, **no
  go.mod/go.sum**, **no deploy/docker changes**; `/readyz` + `/version` routes
  present.
- Build: `docker build --build-arg VERSION=d9881a0c5dfb27577149752b903051bbf00b91cd -f deploy/docker/Dockerfile -t nexus-api:latest -t nexus-api:<sha> .`
  (rebuilt with the GO-time backup dir; build result recorded in
  `20261215T002531Z/build-result.txt`). Deployed image
  `sha256:25f104b536b3a7f11647f1216f9798701abdfd426b6e2889bccef9a88319dada`.
- Deploy command (run in `/opt/nexus/repo`):
  `docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml up -d --no-deps api`
  → `nexus-api-1 Recreate/Recreated/Starting/Started`.
  Compose did not build; `nexus-api:latest` pointed at the new image.
- No migration container was run; Goose stayed at version 21.

### Smoke results (HTTPS through local Caddy, after cleanup as well)

| Check | Result |
|---|---|
| `GET /healthz` | 200 `{"status":"ok"}` |
| `GET /readyz` | 200 `{"database":"ok","status":"ready"}` |
| `GET /version` | 200 `{"version":"d9881a0c5dfb27577149752b903051bbf00b91cd"}` |
| `GET /v1/config` | 200 (same features/registration as before) |
| unauth `GET /v1/chats` | 401 |
| unauth `GET /v1/users/me` | 401 |
| unauth `GET /v1/calls/history` | 401 |
| `POST /v1/auth/login` `{}` | 401 (not 5xx) |
| `GET /livekit/` | 200 |
| API container | image `25f104b5…`, status running, restarts 0, started 2026-12-15T00:25:53Z |
| API logs since deploy | 24 lines, 0 matches for `panic|fatal|deadlock|"level":"ERROR"`; normal startup then `dispatcher stats` |
| Postgres / Caddy / LiveKit / migrate | start times unchanged: 2026-12-03T18:43:10Z / 2026-12-06T18:29:17Z / 2026-12-12T20:27:47Z / 2026-12-12T20:31:18Z; Postgres+LiveKit healthy, migrate still exited 0 |
| Schema / rows | goose 21 unchanged; `users=4 chats=17 messages=56 sessions=11` unchanged; DB 13 MB |
| Env pass-through | API container env names unchanged (incl. `NEXUS_LIVEKIT_API_KEY/SECRET/URL`, email, OTP pepper, admin token); values never printed |

No production QA credentials/token were available (lead confirmed none), so the
authenticated read smoke was not possible; no accounts were created and no
tokens were stored or printed. The checks above plus unchanged DB counts/schema
and auth-layer 401/4xx responses are the available evidence that existing
auth/chat routing survived the deploy.

---

## 5. Safe cleanup

Executed only the two permitted commands, after deploy + smoke success:

```bash
docker builder prune -af   # Total: 10.58GB
docker image prune -f      # Total reclaimed space: 0B (no dangling images)
```

No `docker system prune`, volume prune, container prune, compose down, or
manual `/var/lib/docker` changes were run.

| Metric | Before cleanup (post-deploy) | After cleanup |
|---|---|---|
| `docker system df` Images | 13 total / 5 active / 1.438 GB | 13 / 5 / 1.438 GB |
| Build Cache | 60 entries / 10.58 GB (9.912 GB reclaimable) | **0 entries / 0 B** |
| Containers | 5 total / 4 active / 53.25 kB | unchanged |
| Local Volumes | 4 / 108.8 MB / 0 B reclaimable | unchanged |
| Dangling images | 0 | 0 |
| Disk `/` | 17G used / 23G avail (42%) | **6.5G used / 33G avail (17%)** |
| Containers inspect diff | — | empty (API still `25f104b5…`, running; all start times unchanged) |
| Volumes / networks diff | — | empty |
| TLS cert diff | — | empty (same cert, expires 2027-03-04) |
| Goose / DB rows | 21 / users=4 chats=17 messages=56 sessions=11 | identical |
| Post-deploy health probes | all 200/401 as above | identical after cleanup |

The rollback tag `nexus-api:pre-stage162-20261215T002531Z` and the old image
`0332e1f7…` remain present; `nexus-api:latest` and `nexus-api:d9881a0…` point at
the deployed image.

### Rollback prepared (not needed)

If smoke had failed, the prepared rollback was:
`docker tag nexus-api:pre-stage162-20261215T002531Z nexus-api:latest` then
`docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml up -d --no-deps --no-build --force-recreate api`,
followed by `/healthz` verification, logs saved, and repository checked out
back to `f997c81…`. The deploy script would have exited non-zero before
cleanup; cleanup was never run on failure.

---

## 6. Remaining notes

- Authenticated production read smoke is **not** covered (no credentials); see
  section 4. Unauthenticated route/auth checks and unchanged DB state are the
  evidence available.
- The pre-deploy API had no `/version`; its commit was inferred as `f997c81`
  from checkout/build timestamps. `/version` now proves the deployed SHA.
- Staged candidate images from CI iteration remain tagged on the host
  (`nexus-api:ac09b48…`, `:cc7c80e…`, `:8dc17cd…`, `:342a350…`, `:d9881a0…` and
  three rollback tags; images total 13 / 1.438 GB). Only dangling images were
  eligible for pruning; tagged candidates were intentionally left. They can be
  removed later with explicit `docker rmi` if disk space is needed.
- The two pre-existing untracked `deploy/docker/*.bak` files remain in
  `/opt/nexus/repo` (deliberately preserved).
- Caddy `Caddyfile`/compose did not change; Caddy was not reloaded, Postgres
  and LiveKit were not restarted, and no migrations ran.
- TLS certificate expires 2027-03-04 (Caddy-managed, untouched).
- Evidence (outside git): `/opt/nexus/backups/20261214T215339Z`,
  `20261214T221440Z`, `20261215T002531Z` (deploy logs, API logs, system df
  before/after, health/TLS snapshots, diff files, checksums).
