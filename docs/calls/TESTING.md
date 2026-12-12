# NEXUS calls: two-client end-to-end testing

Status: **executable harness committed; executed successfully on this
checkout.** The harness brings up the real stack (PostgreSQL, the `nexus-mvp`
API binary, a real LiveKit SFU) and drives **two independent accounts/devices**
through the whole call lifecycle with **real WebRTC audio/video** and a **real
MLS-derived E2EE media key**. Nothing about the media plane is stubbed; when a
component is unavailable the phase is reported `SKIPPED` with the exact blocker
and never counted as a pass.

Tested snapshot (see [Results](#results-this-environment)):

| | |
|---|---|
| Branch / commit | `release-alpha` @ `f997c81` (harness files new/uncommitted in this snapshot) |
| Date | 2026-12-12 |
| Host | Windows 11, Windows PowerShell 5.1 / pwsh 7 compatible script |
| Result | **10/10 phases executed, 231/231 steps passed, 0 failed, 0 skipped** (~46 s) |
| Also verified | `-SkipLiveKit` fallback: 6 phases executed, 4 skipped with explicit blockers |

Components exercised in the full run:

| Component | Version / endpoint |
|---|---|
| PostgreSQL | bundled PostgreSQL 17 `.tools/pg`, `127.0.0.1:55432`, db `nexus_calls_e2e` (re-created per run) |
| NEXUS API | `cmd/nexus-mvp` built from the checkout, `http://127.0.0.1:18080` (+ a second instance without LiveKit env on `:18081`, own db `nexus_calls_e2e_nolk`) |
| LiveKit SFU | real `livekit-server v1.13.9` (downloaded, SHA-256 verified), `ws://127.0.0.1:7880` |
| Clients | two independent headless Chromium/Edge 159 contexts running official `livekit-client 2.26.3` |
| E2EE key | derived by the real `nexus-crypto` MLS exporter (`scripts/calls/keygen`), epoch 1, 32-byte key |

---

## 1. What this proves, and what it does not

Proven on this host (all steps in
`.tools/call-harness/logs/two-client-calls-report.json`):

- real accounts are created through the email-verified registration flow and
  two devices get independent sessions;
- call create/accept over real HTTP returns a **real HS256 LiveKit token** that
  verifies with the API secret, is bound to `room = call_id` and
  `identity = device_id`, lives exactly 600 s, has no admin grants and is
  rejected with a wrong secret;
- call signalling (`call.invite` / `call.accept` / `call.end` / `call.cancel`)
  arrives over the real `/v1/ws` delivery socket, carries no LiveKit
  credentials, and a reconnected socket recovers the event it missed while
  offline;
- **two independent clients join the real SFU, publish audio+video and decode
  each other's frames** (WebAudio RMS > 0, non-black video frames);
- with the **real MLS-derived call key on both sides**, LiveKit's
  insertable-streams E2EE is active and media still decodes -> the two
  participants derived the same key; the key never appears in any client HTTP
  request;
- with a **wrong (legitimately derived, different-call) key**, both clients keep
  E2EE enabled but **decode nothing** (`InvalidKey: Decryption failed`) ->
  fail-closed media;
- a disconnected client can **reconnect with a freshly minted token from
  `GET /v1/calls/{id}`, re-derive the key and resume media**;
- the SFU enforces tokens: tampered / wrong-secret / expired tokens are
  rejected at the signal connection, and a valid `canPublish=false` token can
  subscribe but cannot publish;
- **no media key, API secret or JWT is stored in PostgreSQL, call events
  (`device_outbox`), API logs, LiveKit logs or the report/artifacts.**

Not proven by this harness (deliberate, see [В§8](#8-what-is-not-covered-blockers)):

- physical iOS/Android clients, CallKit/PushKit, device audio sessions вЂ” no
  Xcode/Android build or device/credentials in this environment;
- the **shipped app's** E2EE wiring: it is still DTLS-SRTP only (see
  [E2EE.md](E2EE.md) В§8.3); the harness verifies the media-plane E2EE mechanism
  with an MLS key, not the mobile integration;
- a deployed LiveKit on the VPS and packet-level capture of the SFU вЂ” the SFU
  is real and local; the operational deployment is covered by
  [DEPLOYMENT.md](DEPLOYMENT.md).

---

## 2. Files

| Path | Role |
|---|---|
| `scripts/calls/e2e-calls.ps1` | orchestrator: PostgreSQL + migrations, Node deps, API binary build, keygen build, LiveKit download/config/start, no-LiveKit control instance, driver run, log scan, cleanup |
| `scripts/calls/run-two-client-calls.mjs` | the test driver: REST/WS/JWT assertions, two real browser clients, E2EE, wrong-key, reconnect, token enforcement, DB/log leak scan, JSON report |
| `scripts/calls/no-livekit-check.mjs` | fail-closed check against an API process with LiveKit env unset (runs on its own database before the main run) |
| `scripts/calls/lib/api.mjs` | real REST client, client-side registration/device-certificate crypto, JWT verification, delivery WebSocket with ACKs |
| `scripts/calls/lib/browser.mjs` | static server for the browser client + Playwright/Chromium launcher + media sampling |
| `scripts/calls/lib/report.mjs` | phase/step reporting (`EXECUTED` / `SKIPPED` / `FAILED`), JSON report, secret/JWT redaction |
| `scripts/calls/web/client.{html,js}` | in-browser endpoint: `livekit-client` join/publish, WebAudio/canvas media meters, E2EE status |
| `scripts/calls/keygen/` | standalone Rust helper: two in-memory MLS clients derive + confirm the same call key (`nexus-crypto`, path dependency only) |
| `scripts/calls/package.json` | pinned harness npm dependencies (`livekit-client 2.26.3`, `playwright-core 1.57.0`) |

All runtime artifacts (downloads, npm install, binary builds, logs) go to
`.tools/call-harness/` which is git-ignored. The harness never proxies or
re-encodes media: browsers talk WebRTC to LiveKit directly.

---

## 3. Requirements

- Windows: Windows PowerShell 5.1+ or PowerShell 7. Any execution policy must be
  bypassed for the script (documented in the commands).
- `node` 20+ on `PATH` (tested v24.19.0) and npm.
- A Chromium browser for the two real clients: Microsoft Edge or Google Chrome
  is auto-detected on Windows/macOS/Linux, or pass `-BrowserPath`. In CI
  install Chromium (`npx playwright install chromium` into the harness npm dir)
  or a distro `chromium` package.
- `.tools/go/bin/go.exe` with a Go toolchain (the repo's bundled toolchain) to
  build `cmd/nexus-mvp`. Pass `-SkipApiBuild` to reuse an existing build.
- `.tools/pg/dist/pgsql` (bundled PostgreSQL) **or** `-Dsn <dsn>` pointing at an
  already-migrated exclusive database (CI case). The default run re-creates
  `nexus_calls_e2e` and `nexus_calls_e2e_nolk`; use `-ReuseDb` to keep an
  existing database (registration rate limits are database-backed, so a reused
  database can hit signup limits вЂ” re-create it for repeated runs).
- First run downloads `livekit-server v1.13.9` from GitHub releases and verifies
  its SHA-256 against `checksums.txt` (network needed once). Reuse later with
  the same version; override with `-LiveKitBin`.
- Rust `cargo` (optional): builds `scripts/calls/keygen`. Without it the
  E2EE/wrong-key phases are reported `SKIPPED`, everything else runs.
- The harness starts/stops its own API and LiveKit processes; PostgreSQL is
  re-used if already running on `127.0.0.1:55432` (it is not stopped).

---

## 4. How to run

From the repository root:

```powershell
# Full run: real PostgreSQL + real API + real LiveKit v1.13.9 + two real browsers
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1

# Keep the services up after the run (debugging), custom ports/log dir
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1 -KeepServices -ApiPort 18090 -LiveKitPort 7890

# Fallback when no LiveKit is available: everything up to token issuance +
# signalling is executed; media/E2EE/token-enforcement phases are SKIPPED with
# an explicit blocker (never stubbed, never counted as passes)
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1 -SkipLiveKit

# CI with an external database and an installed Chromium
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1 `
  -Dsn 'postgres://user:pass@127.0.0.1:5432/nexus_ci?sslmode=disable' `
  -SkipDownload -LiveKitBin /usr/local/bin/livekit-server -BrowserPath /usr/bin/chromium
```

Useful parameters: `-SkipLiveKit`, `-SkipBrowser`, `-SkipCargoBuild`,
`-SkipDownload`, `-SkipApiBuild`, `-ReuseDb`, `-KeepServices`, `-Dsn`, `-Port`,
`-PgUser`, `-Database`, `-ApiPort`, `-LiveKitPort`, `-LiveKitVersion`,
`-LiveKitBin`, `-BrowserPath`, `-NpmDir`, `-ReportDir`, `-NodeExe`.

Exit code: `0` = every executed phase passed, `1` = an executed assertion
failed. **`0` with skipped phases is a partial result**: CI that requires media
proof must also assert `phasesSkipped == 0` in
`.tools/call-harness/logs/two-client-calls-report.json`.

Run duration on this host: ~46 s for the full run after the first download and
first npm/cargo build (the very first run also downloads LiveKit and compiles
the keygen helper, ~1вЂ“2 min).

---

## 5. What each phase does

| # | Phase | Executes | Skips when |
|---|---|---|---|
| 1 | `environment` | `/healthz`, records API/SFU URLs, git sha, node version, blockers | вЂ” |
| 2 | `accounts` | registers 3 accounts through `/v1/registrations` (real one-time codes read from the API's file-mail delivery), logs in 3 devices with account-signed device certificates, creates the direct chats | вЂ” |
| 3 | `no-livekit` | second API process with `NEXUS_LIVEKIT_*` unset: create call must be `503 livekit_unavailable` and fabricate no token; only `accounts` still works | control run not provided |
| 4 | `signalling` | 2 delivery WebSockets; create call; JWT HMAC/claims checks; invite event; idempotent replay (no 2nd invite); busy; authz (initiator/third party accept); accept; accept replay; GET call tokens; non-participant 404; history without credentials; end + events + idempotent replay; ended call mints no token | вЂ” |
| 5 | `media-plain` | create+accept call; two headless browser clients join the SFU, publish real audio+video, subscribe, decode peer media (RMS / non-black frames), per-device participant identities, E2EE-off control | `SKIP_LIVEKIT=1` or no browser |
| 6 | `e2ee` | MLS keygen for this `chat_id`/`call_id`; both clients derive the same 32-byte key (envelope accepted by the peer); browsers join with E2EE, publish, decode peer media, E2EE status true, no encryption errors, key absent from all HTTP requests | no LiveKit / no browser / no keygen |
| 7 | `wrong-key` | same call: client A uses the correct key, client B a legitimately derived wrong-call key; both have E2EE active but decode nothing; B then reconnects with a fresh token + the correct key and media recovers | no LiveKit / no browser / no keygen |
| 8 | `token-enforcement` | tampered, wrong-secret and expired tokens rejected by the SFU; valid `canPublish=false` token can subscribe and cannot publish | `SKIP_LIVEKIT=1` |
| 9 | `ws-reconnect` | callee's delivery socket is dropped while the caller cancels; the reopened socket replays the missed `call.cancel` in order (ACKed events are not replayed) | вЂ” |
| 10 | `no-leak` | `information_schema` column check, `pg_dump` of `calls`/`call_participants`/`device_outbox`/`messages` scanned for secret/JWT/call-key patterns, API/LiveKit log scan, browser-console scan; report/log artifacts redacted | partial if `psql`/logs absent (reported `SKIPPED` with blocker) |

When an assertion fails the driver keeps collecting diagnostics for the phase
(e.g. page metrics, events, console tail) but the run exits non-zero and later
phases still run вЂ” a live call left by a failed phase is terminated by a
cleanup step so the next phase is not poisoned by `409 busy`.

---

## 6. Results (this environment)

Command actually executed (canonical run 14, after 2 previous full green runs
and a `-SkipLiveKit` green run):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1
```

```
phases: 10 executed, 0 skipped, 0 failed; steps: 231 executed, 0 skipped, 0 failed
HARNESS RESULT: ALL EXECUTED PHASES PASSED
```

Selected evidence from
`.tools/call-harness/logs/two-client-calls-report.json`:

**LiveKit token claims** (create, `iss` masked here; HMAC verified with the
real API secret and rejected with a wrong secret):

```json
{ "iss": "<harness api key>", "sub": "<device A ULID>",
  "iat": 1797107365, "nbf": 1797107360, "exp": 1797107965,
  "video": { "roomJoin": true, "room": "<call ULID>",
             "canPublish": true, "canSubscribe": true } }
```

`exp - iat = 600`, no `roomAdmin/roomCreate/roomList/roomRecord`, token does not
contain the secret, `expires_at` matches `exp`, and a fresh `GET /v1/calls/{id}`
minted a new token with a later `iat`.

**Real media, plain WebRTC (phase `media-plain`)** вЂ” measured from the decoded
remote tracks (12 samples each over 3 s):

| Client | peer audio mean RMS | peer video frames decoded | non-black frames |
|---|---|---|---|
| A | 0.063 (max mean) | 37 | 37 |
| B | 0.056 (max mean) | 72 | 72 |

**E2EE with the real MLS-derived key (phase `e2ee`)**:

```
keygen: epoch=1, keys_equal=true, envelope_bytes=166, envelope_accepted=true,
        keys_distinct_for_other_call=true, key length=32 bytes
A decodes B: audio max mean RMS 0.054, video 33/33 non-black frames
B decodes A: audio max mean RMS 0.060, video 68/68 non-black frames
both clients: room E2EE active, local E2EE active, no EncryptionError
network requests from both pages: 8, occurrences of the key in any URL/body: 0
```

**Wrong key (phase `wrong-key`)** вЂ” with E2EE active on both sides:

```
A decodes B: audio max mean RMS 0.000, video 0/0 frames
B decodes A: audio max mean RMS 0.000, video 0/0 frames
EncryptionError: "InvalidKey: Decryption failed: OperationError"
```

Then B disconnected, fetched a fresh token (`GET /v1/calls/{id}`, new `iat`),
rejoined with the key its own MLS state derives and **media recovered**:

```
A decodes B again: audio max mean RMS 0.062, video 35/35 non-black frames
B decodes A again: audio max mean RMS 0.059, video 65/65 non-black frames
second successful room join observed by the client
```

**SFU token enforcement (phase `token-enforcement`)**:

| Attempt | SFU result |
|---|---|
| tampered signature | rejected: `invalid authorization token: token signature is invalid` |
| signed with wrong secret | rejected: `token signature is invalid` |
| expired token signed by the real key | rejected: `token has invalid claims: token is expired` |
| valid token, `canPublish=false` | joins, publish fails: `failed to publish track, insufficient permissions` |

**Signalling + authorization (phase `signalling`)**: invite delivered to the
callee device only (event payload has no `livekit` key / no token), idempotent
create replay returns `200 duplicate:true` with no second invite, both busy
cases return `409 busy`, initiator accept returns `403`, a third party gets
`404 not_found`, history and `GET` after end return metadata with no `livekit`
object, end is idempotent and fanned out to the callee's socket.

**No-leak scan (phase `no-leak`)**:

- `calls` / `call_participants` schema: 18 columns, all metadata вЂ” zero columns
  matching `media|key|secret|token|sdp|candidate|recording|blob`;
- `pg_dump` of `calls`, `call_participants`, `device_outbox`, `messages`
  (20,825 bytes) contains no LiveKit secret, no call key (hex or Base64URL), no
  JWT, no `NXEK` envelope;
- `device_outbox` call events whose payload contains `livekit`: **0**;
- API log (6,969 bytes), control-API log, LiveKit log (233,697 bytes): no
  secret/JWT/key material;
- browser console of the 6 real-call pages: no key material / raw token (7
  SDK log lines show the SDK's `access_token=%3Credacted%3E` redaction);
- the report JSON and all harness logs are redacted (`<redacted>`, `<JWT>`):
  verified that the LiveKit secret and JWT-shaped strings do not appear.

Call rows left behind: `ended: 6`, `busy: 1` (metadata only).

---

## 7. Skips, fallback modes and CI

The harness reports each unavailable component as `SKIPPED` with a blocker. The
captured `-SkipLiveKit` run on this host:

```
phases: 6 executed, 4 skipped, 0 failed; steps: 98 executed, 4 skipped, 0 failed
HARNESS RESULT: ALL EXECUTED PHASES PASSED

SKIPPED media-plain:   media skipped: SKIP_LIVEKIT=1 (no real LiveKit SFU in this run)
SKIPPED e2ee:          E2EE media skipped: SKIP_LIVEKIT=1 (no real LiveKit SFU in this run)
SKIPPED wrong-key:     wrong-key/reconnect media skipped: SKIP_LIVEKIT=1
SKIPPED token-enforcement: SFU token enforcement skipped: SKIP_LIVEKIT=1
```

In that mode the run still proves: account/device flow, full signalling state
machine over real HTTP/WS, LiveKit token minting and claims, no-LiveKit
fail-closed `503`, busy/idempotency/authorization, WS reconnect backlog, and the
database/log no-leak scan. It reports "no LiveKit SFU" as the blocker for media
вЂ” not a stub.

Other skips and their exact reasons: no Chromium/Edge (`SKIP_BROWSER=1` or
`-SkipBrowser`) skips every browser phase; no Rust/cargo or missing
`nexus-call-keygen` skips the E2EE phases with the build instruction; missing
`psql`/`pg_dump` downgrades part of the no-leak phase to `SKIPPED` (logs are
still scanned).

CI notes:

- run the driver (`scripts/calls/run-two-client-calls.mjs`) on Linux is
  supported (the orchestrator is PowerShell; in a Linux CI use `pwsh`, or reuse
  the driver directly with the env set by `e2e-calls.ps1` вЂ” see
  `run-two-client-calls.mjs` header for the exact environment variables);
- install a Chromium and point `BROWSER_PATH`/`-BrowserPath` at it (Playwright
  browser download is not needed for the driver itself beyond
  `playwright-core`, which is pinned and installed into
  `.tools/call-harness/npm`);
- LiveKit: download the same pinned release or provide `-LiveKitBin`; the
  harness config binds the SFU to `127.0.0.1` and needs the RTC TCP/UDP ports
  it chooses (`-LiveKitPort`, defaults 7880/7881/7882);
- external database: pass `-Dsn`; the database must be migrated by the caller
  (the harness only migrates the databases it creates);
- first run needs network for the LiveKit release; subsequent runs are offline
  if the binary, npm modules and cargo artifacts are cached;
- CI gate: require `phasesFailed == 0` **and**, if media proof is required,
  `phasesSkipped == 0` in `.tools/call-harness/logs/two-client-calls-report.json`.
- artifacts to keep: `two-client-calls-report.json`, `two-client-calls.log`,
  `two-client-calls-summary.txt`, `driver.console.log`,
  `browser-<page>-console.log`, `no-livekit-check.json`, `api*.log`,
  `livekit*.log`.

---

## 8. What is not covered (blockers)

1. **Physical devices / platform clients.** No Xcode, Android SDK, Apple/Google
   credentials or devices exist in this environment, so iOS/Android calls,
   CallKit/PushKit, audio-session routing, camera/speaker behaviour and real
   networks are not exercised here. Use the two-device procedure in
   [В§9](#9-two-device-manual-procedure-real-iosandroid--deployed-livekit).
2. **Mobile E2EE integration.** Shipped calls are DTLS-SRTP only вЂ” the UI and
   [E2EE.md](E2EE.md) say so. The harness proves the LiveKit frame-cryptor path
   with an MLS-derived key; enabling it in the apps still requires the
   integration points in [E2EE.md](E2EE.md) В§7 (key provider hook, `NXEK`
   envelope routing, KeyProvider encoding parity on the pinned SDKs). Until
   that two-device test passes, do not claim E2EE in the apps.
3. **Deployed media plane.** The SFU here is a real local LiveKit. Production
   `/livekit` ingress, TURN/UDP firewall and capacity are the operator steps in
   [DEPLOYMENT.md](DEPLOYMENT.md) and `deploy/calls/README.md`; verify them with
   the same two-device procedure against the deployed URL.
4. **Packet-level SFU capture.** The harness proves E2EE by construction (the
   plaintext key never reaches the server, and wrong-key clients cannot decode).
   A server-side packet capture would be additional operational evidence, not a
   substitute for a test that leaks plaintext to observers.

---

## 9. Two-device manual procedure (real iOS/Android + deployed LiveKit)

Use this after `deploy/calls/` is deployed per
[deploy/calls/README.md](../../deploy/calls/README.md) and the API container has
`NEXUS_LIVEKIT_API_KEY/SECRET/URL`. Needed: two physical devices (ideally
iOS + Android), two accounts, app builds that contain a working LiveKit client.

Before touching the phones, verify the server side from a workstation. Both
accounts need a direct chat (`POST /v1/chats/direct`), then:

```bash
API=https://<nexus-domain>
A=<account A token>; AD=<device A id>; B=<account B token>; BD=<device B id>
CHAT=<direct chat id>

# 1. A calls B; response must contain call_id + livekit {url, token, room, identity}
curl -sS -X POST "$API/v1/chats/$CHAT/calls" \
  -H "Authorization: Bearer $A" -H "X-Device-Id: $AD" -H 'Content-Type: application/json' \
  -d "{\"kind\":\"audio\",\"client_call_id\":\"$(uuidgen)\"}"

# 2. decode the token (payload is base64url); expect sub=device id,
#    video.room=call_id, exp-iat=600, no admin grants
TOKEN=<livekit.token>; echo "$TOKEN" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null; echo

# 3. B accepts; response has B's livekit token
curl -sS -X POST "$API/v1/calls/$CALL_ID/accept" \
  -H "Authorization: Bearer $B" -H "X-Device-Id: $BD"

# 4. non-participants must not see the call; end as either participant:
curl -sS "$API/v1/calls/$CALL_ID" -H "Authorization: Bearer $B" -H "X-Device-Id: $BD"
curl -sS -X POST "$API/v1/calls/$CALL_ID/end" \
  -H "Authorization: Bearer $A" -H "X-Device-Id: $AD"
```

On the devices (both apps built from this branch, signed in as A and B):

1. A opens the direct chat and taps call (audio, then repeat video).
2. Expected: B rings within a second (sound/CallKit UI); answering creates
   media in both directions: hearing/seeing the peer, mute works, camera works,
   speaker/receiver switch works, lock screen shows the call.
3. Put one phone in airplane mode for ~10 s, then restore: the client should
   rejoin the same room (it fetches a fresh token from `GET /v1/calls/{id}`),
   media resumes; no new call/invite must be created.
4. Hang up from either side: both UIs end, call history shows the call; the
   other device cannot rejoin (no fresh token is minted for an ended call).
5. Repeat with a second direct chat while a call is active: create must be
   `409 busy` on the busy side.
6. Reject/cancel/timeout: B rejects -> existing behaviour; A cancels while
   ringing -> B stops; leave a call ringing 30 s -> it becomes `missed` on both.
7. **E2EE status**: until the mobile E2EE integration from
   [E2EE.md](E2EE.md) В§7 is done and verified on two devices, the app must keep
   saying media is **DTLS-SRTP, not E2EE**. Verify a call still connects with
   E2EE disabled; enabling E2EE and re-running this procedure is the gate for
   changing the UI wording.

Server-side checks after the device test:

```bash
# metadata only, no media/key/token columns or values (run on the API host)
psql "$NEXUS_DATABASE_URL" -Atc \
  "SELECT column_name FROM information_schema.columns WHERE table_name IN ('calls','call_participants') ORDER BY 1"
psql "$NEXUS_DATABASE_URL" -Atc \
  "SELECT count(*) FROM device_outbox WHERE type LIKE 'call.%' AND payload::text LIKE '%livekit%'"   # expect 0
psql "$NEXUS_DATABASE_URL" -Atc "SELECT status || ':' || count(*) FROM calls GROUP BY status"
psql "$NEXUS_DATABASE_URL" -Atc \
  "SELECT count(*) FROM calls c WHERE row_to_json(c)::text ~ 'eyJ|NXEK'"                            # expect 0

# API + LiveKit container logs must contain no API secret / JWT / call key
docker compose -f deploy/docker/compose.prod.yml logs api | grep -E 'eyJ|NXEK|<livekit-secret>' || echo 'clean'
docker compose -f deploy/calls/docker-compose.yml logs livekit | grep -E 'eyJ|NXEK|<livekit-secret>' || echo 'clean'
```

Capture for the record: call ids, both device models/OS versions, app build
hashes, LiveKit server version, `docker stats --no-stream`, network type
(Wi-Fi/cellular), and the server-side query outputs. A call that connects but
has one-way audio is a device/audio-session or firewall issue, not a signalling
one вЂ” compare the LiveKit container logs and the RTC ports
(`7881/tcp`, `3478/udp`, `50000-60000/udp`) from the deployment runbook.

---

## 10. Observed behaviour worth knowing

- **Third-party accept returns `404 not_found`, not `403`.** The example table
  in [ARCHITECTURE.md](ARCHITECTURE.md) В§4 says `403 forbidden` for a third
  party, but `internal/mvp/calls.go` deliberately answers `404` so a
  non-participant cannot confirm that a call id exists. The harness asserts the
  implemented (privacy-preserving) behaviour and records the doc discrepancy.
- **ACKed events are not replayed.** After a socket drop, `since_seq=0` replays
  only events that were not ACKed; an event delivered and ACKed before the drop
  is not re-sent. The harness asserts exactly that (the cancel missed while
  offline is replayed; the invite is not duplicated).
- **LiveKit's remote-participant encryption flag** is reported once the peer
  publishes encrypted tracks, so the harness publishes before waiting for the
  E2EE state; local E2EE state is true immediately after
  `room.setE2EEEnabled(true)`.
- **Headless video can take a few seconds to start rendering.** The media
  phases wait for decoded output (RMS / non-black frames) before sampling
  instead of sampling immediately after track-subscribed events.
- **The negative-token page logs one raw invalid token** in *Chromium's own*
  console message for the failed signalling WebSocket URL. That page is excluded
  from the browser-console token scan and the exclusion is reported as evidence;
  it is a negative-test input, not a server-side leak (server logs stayed clean).
- **Registration is rate-limited per network/email** and the limits are stored
  in PostgreSQL (`abuse` tables). Repeated runs against the same database can
  hit `429 too_many_attempts`; the harness re-creates its database each run by
  default. With `-Dsn`, point it at a fresh/exclusive database.
- The harness refuses to fake anything: if LiveKit/browser/keygen is missing the
  phase is `SKIPPED` with the blocker; if a call would be created without
  LiveKit configuration the API must answer `503 livekit_unavailable` and the
  harness asserts that no token is fabricated.

---

## 11. Troubleshooting

| Symptom | Fix |
|---|---|
| `cannot be loaded because running scripts is disabled` | run with `powershell -ExecutionPolicy Bypass -File ...` (as in В§4) |
| `PostgreSQL binaries not found` | pass `-Dsn` to an existing PostgreSQL, or restore `.tools/pg` |
| `429 too_many_attempts` during accounts phase | re-create the database (default) or use a fresh `-Dsn` database; `-ReuseDb` keeps old limits |
| `LiveKit did not listen` | check `.tools/call-harness/logs/livekit.err.log`; ensure ports 7880/7881/7882 are free; re-run with `-LiveKitPort 7990` |
| `no Chromium/Edge browser found` | install Edge/Chrome or pass `-BrowserPath`; for CI install `playwright-core` browsers or a distro chromium |
| E2EE phases `SKIPPED` with `KEYGEN_BIN not found` | install Rust and run without `-SkipCargoBuild` (or point `KEYGEN_BIN` at a built `nexus-call-keygen`) |
| a media assertion flakes on a very slow machine | the harness already waits for decoded frames; increase timeouts in `run-two-client-calls.mjs` (`waitForDecodedMedia`, `waitForRemoteTracks`) or run on a host with a GPU-less but idle CPU |
| report/summary says OK but your CI needs media | assert `phasesSkipped == 0` in the report (В§6) |

---

## 12. Artifacts

Default output directory `.tools/call-harness/logs/` (git-ignored):

| File | Content |
|---|---|
| `two-client-calls-report.json` | full per-phase/step report with diagnostics and evidence |
| `two-client-calls-summary.txt` | human summary (phases/steps/blockers) |
| `two-client-calls.log` | timestamped driver log (same content as the console) |
| `driver.console.log` | console output of the Node driver |
| `browser-<page>-console.log` | per-page SDK console (media phases), tokens redacted by the SDK |
| `no-livekit-check.json` | fail-closed control-run evidence |
| `api.out.log`, `api.err.log`, `api-nolk.*.log`, `livekit.*.log` | API/SFU service logs used by the no-leak scan |

The generated LiveKit API key/secret for the local SFU is kept only in
`.tools/call-harness/livekit-key.txt` (git-ignored); it is not the production key
and never appears in committed files. The report/log writers redact
JWT-shaped strings and the configured secret before writing.

