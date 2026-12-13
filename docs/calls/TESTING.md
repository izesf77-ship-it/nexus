# NEXUS calls: end-to-end testing (browser harness + mobile integration verification)

Status: **executable browser/backend harness + mobile static verification; both
executed on this checkout.** The harness brings up the real stack (PostgreSQL, the
`nexus-mvp` API binary, a real LiveKit SFU) and drives **two independent
accounts/devices** through the whole call lifecycle with **real WebRTC
audio/video** and a **real MLS-derived E2EE media key**. Nothing about the media
plane is stubbed; when a component is unavailable the phase is reported `SKIPPED`
with the exact blocker and never counted as a pass.

**Browser tests are not device proof.** No iPhone/Android phone, Xcode, Android
SDK or Apple/Google credentials exist on this host, so real device audio/video,
CallKit/PushKit, audio routing on hardware and cross-device E2EE are
**BLOCKED** — use the two-device matrix in [В§9](#9-two-device-manual-matrix-iphone--android-production).
What *was* executed for the mobile path: the shared iOS/Android call core and its
build artifacts were verified from source/packaging with
`scripts/calls/verify-mobile-call-core.mjs` (see [В§13](#13-mobile-shared-call-core-verification-executed)),
and the server side of a real call can be diagnosed with
`scripts/calls/diagnose-mobile-call.ps1` (see [В§14](#14-diagnostic-runbook-for-a-real-device-call)).

Tested snapshot (see [Results](#results-this-environment); the current pass is
the stage-12 NXEK / peer-confirmed E2EE verification in [В§17](#17-stage-12-nxek--peer-confirmed-e2ee-verification-this-qa-pass)):

| | |
|---|---|
| Branch / commit | `release-alpha` @ `560284d` + the uncommitted stage-12 tree (11 modified product files under `ios/` and `Sources/NexusAndroid/`, 3 new test files under `ios/Tests/`, this harness addition and this doc; `git status` lists them in [В§17.1](#171-what-was-verified-and-how)) |
| Date | 2026-12-13 |
| Host | Windows 11, Windows PowerShell 5.1 (no `pwsh` on this host), headless Microsoft Edge |
| Browser E2E result | **10/10 phases executed, 231/231 steps passed, 0 failed, 0 skipped** (~51 s, final stage-12 run `20261213T094042-4336c5` on commit `27bf7b5` + the uncommitted harness fix; 10/10 no-leak steps EXECUTED) |
| Backend Go tests | `internal/mvp` on the stage-12 tree: **99 passed, 0 failed, 0 skipped** (includes the 8 call/LiveKit/signalling tests) |
| Rust tests | `cargo test -p nexus-crypto --features test-faults --all-targets`: **85 passed, 0 failed**; plain variant: **83 passed, 0 failed** (difference is exactly the 2 `#[cfg(feature = "test-faults")]` persistence tests вЂ” [В§17.3](#173-83-vs-85-rust-test-count-explained)) |
| MLS harness | `scripts/e2e-mls.ps1`: **5/5 E2E tests PASS** |
| Production probe | `GET /healthz` 200 `{"status":"ok"}`, unauth `GET /v1/calls/{id}` 401, `GET /livekit/` 200 |
| Mobile build artifacts | APK/IPA hashes match `dist/SHA256SUMS.txt`; LiveKit frameworks/native libs and call/CallKit/E2EE symbols present |
| Mobile static verification | **45/45 checks PASS, 0 FAIL, 0 INFO** вЂ” shared core + iOS binding + Android UI/bridge wiring + `MLSChat` NXEK routing now PASS; see [В§13](#13-mobile-shared-call-core-verification-executed) |
| Stage-12 static NXEK/E2EE verifier | **28 checks PASS, 0 FAIL, 3 INFO/BLOCKED** вЂ” send/receive, not-in-history, mandatory peer gate, wrong/wrong-call/wrong-group/stale/duplicate/early envelopes, SDK failure gate, rotation success/failure, retire on terminal, reconnect-no-stale-key, no key/plaintext leaks; the 3 INFO rows are **not passes** (Swift/Kotlin local execution and physical devices are BLOCKED), see [В§17](#17-stage-12-nxek--peer-confirmed-e2ee-verification-this-qa-pass) |
| Devices | **NONE** вЂ” physical iOS/Android audio/video/E2EE/CallKit tests BLOCKED |

Components exercised in the full browser/backend run:

| Component | Version / endpoint |
|---|---|
| PostgreSQL | bundled PostgreSQL 17 `.tools/pg`, `127.0.0.1:55432`, db `nexus_calls_e2e` (re-created per run; the harness now starts the cluster itself) |
| NEXUS API | `cmd/nexus-mvp` built from the checkout, `http://127.0.0.1:18080` (+ a second instance without LiveKit env on `:18081`, own db `nexus_calls_e2e_nolk`) |
| LiveKit SFU | real `livekit-server v1.13.9` (downloaded, SHA-256 verified), `ws://127.0.0.1:7880` |
| Production LiveKit/API | `wss://nexus.valhalla.zoomix-one.ru/livekit` (v1.13.9), API `https://nexus.valhalla.zoomix-one.ru` вЂ” probed read-only, not load-tested |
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
  Xcode/Android build or device/credentials in this environment. **BLOCKED**;
- the **shipped devices'** E2EE: the shared call core now passes the raw
  32-byte MLS key (plus `callID`) to the media client, fails closed without it and
  gates the active phase on SDK-confirmed encryption (verified from source in
  [В§13](#13-mobile-shared-call-core-verification-executed)), but **no device
  has ever decrypted a peer frame** (the matrix in В§9 is BLOCKED). The browser
  harness verifies the media-plane mechanism, not device integration;
- a deployed LiveKit on the VPS and packet-level capture of the SFU вЂ” the SFU
  is real and local; the deployment is probed read-only ([В§13](#13-mobile-shared-call-core-verification-executed))
  and covered operationally by [DEPLOYMENT.md](DEPLOYMENT.md).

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
| `scripts/calls/verify-mobile-call-core.mjs` | static verification of the shared iOS/Android call core: one state machine, explicit `callID`/E2EE key in the media contract, fail-closed gates, Android Kotlin bridge/E2EE options, iOS platform binding, no key logging, build-artifact payloads (see [В§13](#13-mobile-shared-call-core-verification-executed)) |
| `scripts/calls/verify-stage12-e2ee.mjs` | **stage-12** static verification of the NXEK / peer-confirmed E2EE lifecycle: send/receive routing before the chat branch on both platforms, never-in-history, mandatory SDK+peer gate, wrong/wrong-call/wrong-group/stale/duplicate/early envelope handling, bounded retry, rotation success/failure, retire on terminal, reconnect re-derive/resend, and no key/envelope in logs/UI state/persistence/REST/WS/server code (see [В§17](#17-stage-12-nxek--peer-confirmed-e2ee-verification-this-qa-pass)) |
| `scripts/calls/e2e-stage12.ps1` | **stage-12** orchestrator: runs the static verifier, both Rust variants, `go test ./internal/mvp`, the MLS E2E harness, the browser calls E2E harness and the read-only DB/REST/log hygiene diagnostic; writes `stage12-summary.json` with explicit `EXECUTED_PASS` / `EXECUTED_FAIL` / `SKIPPED` / `BLOCKED` rows (never counts a skip as a pass) |
| `scripts/calls/diagnose-mobile-call.ps1` | read-only post-call diagnostics for a real device/server call: LiveKit JWT claims+HMAC+room/identity binding, SFU room participants, API call GET, DB metadata/key-column scan, log scan for JWT/NXEK/key material (see [В§14](#14-diagnostic-runbook-for-a-real-device-call)) |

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
  re-used if already running on `127.0.0.1:55432` (it is not stopped). If it is
  **not** running, the harness now starts the bundled cluster itself and waits
  for `pg_isready` (a TCP accept is not readiness) вЂ” see [В§15](#15-harness-hardening-in-this-qa-pass).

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

Run duration on this host: ~42 s for the full run after the first download and
first npm/cargo build (the very first run also downloads LiveKit and compiles
the keygen helper, ~1вЂ“2 min). A run from a stopped host also starts PostgreSQL
first (~5 s).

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

Command actually executed for this snapshot (fresh re-run on HEAD `2294e48`, run
`20261213T051751-2fd072`; the `-SkipLiveKit` fallback was also verified):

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
  "iat": 1797137330, "nbf": 1797137325, "exp": 1797137930,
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
| A | 0.065 (max mean) | 37 | 37 |
| B | 0.056 (max mean) | 71 | 71 |

**E2EE with the real MLS-derived key (phase `e2ee`)**:

```
keygen: epoch=1, keys_equal=true, envelope_bytes=166, envelope_accepted=true,
        keys_distinct_for_other_call=true, key length=32 bytes
A decodes B: audio max mean RMS 0.058, video 33/33 non-black frames
B decodes A: audio max mean RMS 0.056, video 68/68 non-black frames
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
A decodes B again: audio max mean RMS 0.060, video 33/33 non-black frames
B decodes A again: audio max mean RMS 0.057, video 67/67 non-black frames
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
  (20,818 bytes) contains no LiveKit secret, no call key (hex or Base64URL), no
  JWT, no `NXEK` envelope;
- `device_outbox` call events whose payload contains `livekit`: **0**;
- API log (6,723 bytes), control-API log, LiveKit log (230,240 bytes): no
  secret/JWT/key material;
- browser console of the 6 real-call pages: no key material / raw token (7
  SDK log lines show the SDK's `access_token=%3Credacted%3E` redaction);
- the report JSON and all harness logs are redacted (`<redacted>`, `<JWT>`):
  verified that the LiveKit secret and JWT-shaped strings do not appear.

Call rows left behind: `ended: 6`, `busy: 1` (metadata only).

---

## 7. Skips, fallback modes and CI

The harness reports each unavailable component as `SKIPPED` with a blocker. The
captured `-SkipLiveKit` run on this host (re-verified after the hardening in
В§15, run `20261213T045746-0fb3e4`):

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

1. **Physical devices / platform clients — BLOCKED.** No Xcode, Android SDK,
   Apple/Google credentials or devices exist in this environment, so iOS/Android
   calls, CallKit/PushKit, audio-session routing on hardware, camera/speaker
   behaviour, device E2EE and real networks are not exercised here. This is not
   a soft blocker: it cannot be executed without hardware. Use the exact matrix
   in [В§9](#9-two-device-manual-matrix-iphone--android-production).
2. **Mobile E2EE integration — source-wired, device-unproven.** The shared call
   core requires a 32-byte MLS key for every call (fail closed), passes it plus
   `callID` to the platform media client, gates the active phase on
   SDK-confirmed encryption and retires the key on terminal states; both
   platform media clients (iOS LiveKit and the Android Kotlin bridge) now
   conform to that contract and the Android UI starts calls through the same
   `NXCallService` (verified from source in the shared-core verification
   section). **No device has ever decrypted a peer frame** and the `dist/`
   APK/IPA predate this wiring, so rebuild them in CI and run the В§9 matrix.
   Until that matrix passes, do not claim E2EE in the apps.
3. **Deployed media plane capacity.** The SFU here is a real local LiveKit.
   Production `/livekit` ingress is reachable and probed read-only (200 on
   `/livekit/`), but TURN/UDP firewall, capacity under real calls and
   packet-level behaviour are operator steps in
   [DEPLOYMENT.md](DEPLOYMENT.md) and `deploy/calls/README.md`; verify with the
   same two-device matrix against the deployed URL.
4. **Packet-level SFU capture.** The harness proves E2EE by construction (the
   plaintext key never reaches the server, and wrong-key clients cannot decode).
   A server-side packet capture would be additional operational evidence, not a
   substitute for a test that leaks plaintext to observers.

---

## 9. Two-device manual matrix (iPhone + Android, production)

**Status: BLOCKED on hardware.** Everything below needs two physical devices, a
signed/sideloaded iOS build and an installed Android APK. It has **not** been
executed. When it is executed, record every row in В§9.6 and attach the captures;
a row that is not recorded is not a pass. Read
[В§13](#13-mobile-shared-call-core-verification-executed) first: the shared core
is in place and both mobile platforms are bound to it in source, but no device
has run them yet; every Android row below needs a rebuilt APK from the current
working tree.

Builds / environment to record up front:

| Item | Where to get it |
|---|---|
| iOS build | unsigned IPA `dist/NEXUS-0.1.0-alpha.1-ios-unsigned.ipa` (build 11501, commit `0b2aad9`, SHA-256 `048b6f7fвЂ¦2f26`), signed through Sideloadly/AltStore/ESign; **CallKit/PushKit need a real bundle id + entitlements**, an unsigned dev build can still test in-app calls but not the system call UI |
| Android build | `dist/NEXUS-0.3.2-android-arm64.apk` (build 7, commit `0b2aad9`, SHA-256 `c22ecd14вЂ¦905d`, minSdk 26, arm64-v8a) |
| Backend | `https://nexus.valhalla.zoomix-one.ru` (schema 21, LiveKit env set); verify before the devices: `GET /healthz` 200, `GET /v1/calls/{id}` 401 unauthenticated, `GET /livekit/` 200 |
| LiveKit | `wss://nexus.valhalla.zoomix-one.ru/livekit`, livekit-server v1.13.9, no recording/egress |
| Accounts | A = iPhone account, B = Android account, direct chat Aв†”B exists (`POST /v1/chats/direct`) |
| Operator seat | workstation with `scripts/calls/diagnose-mobile-call.ps1`, LiveKit API key/secret + `NEXUS_DATABASE_URL` (read-only), `adb`, and a Mac with Console.app / `log stream` for the iPhone logs |

Log collection commands (start them before the first call):

```text
# iPhone (on the Mac paired to the phone): the shared core logs through NSLog with
# the "[NEXUS]" prefix (Core/Log.swift), so this captures call state/E2EE/rotation:
log stream --style compact --predicate 'eventMessage CONTAINS "[NEXUS]"' > iphone-call.log
# Apple system CallKit logs are visible in Console.app with subsystem
# com.apple.CallKit (useful when the in-app UI says one thing and CallKit another).

# Android: Kotlin bridge logcat tags (Bridge/Activity/Session/E2EE/Service) plus
# the shared core prints as "[NEXUS] ..." via the Skip print path:
adb logcat -s NexusLiveKitBridge NexusLiveKitSession NexusLiveKitE2EE NexusLiveKitService > android-call.log
adb logcat | findstr "[NEXUS]" >> android-call.log
```

### 9.1 Expected states and log markers

The single call state machine is `NXCallService` (shared by both platforms); the
platform layers only translate. The expected observable states are:

| Layer | States / markers |
|---|---|
| UI state machine (both platforms) | `idle` в†’ `outgoing` or `incoming` в†’ `connecting` в†’ `active` в†’ `ended`/`failed`; phase becomes `active` **only after media connect AND SDK-confirmed E2EE** (`maybeActivateAfterMedia` + E2EE confirmation timeout in `NXCallService.swift`) |
| iOS CallKit | `CXStartCallAction` requested for outgoing / `reportIncoming` for incoming; CallKit shows *connected* only after the service calls `reportConnected` (i.e. after media+E2EE); `reportEnded` on terminal state; mute action maps to the call service; audio session activation happens inside the CallKit window |
| iOS E2EE badge (call screen) | text `РњРµРґРёР°: WebRTC DTLS-SRTP + E2EE (РѕР±С‰РёР№ РєР»СЋС‡)` only after `session.isE2EE == true`; otherwise exactly `РњРµРґРёР°: WebRTC DTLS-SRTP, E2EE РЅРµС‚`. Never claim E2EE from "key delivered" alone |
| Android E2EE state | Kotlin `E2EEState.OK` only after the SDK confirms a live encrypted track (`isE2EEActive()`); missing/wrong key => `error` + `ended(reason=e2ee_key_missing)` and **no room is created** |
| iOS log markers (`[NEXUS] вЂ¦`) | `call start:`, `call accept:`, `call media: <reason>`, `call key: peer envelope verified epoch N`, `call key: epoch M != installed N`, `callkey audio activation timed out`, `call ring timeout` |
| Android logcat markers | `NexusLiveKitBridge`: `error: вЂ¦`, `ended(reason=вЂ¦)` events; `NexusLiveKitSession`: `E2EE setup failed`, `LiveKit.create failed`, `connect failed`, `setE2EEKey failed`; `NexusLiveKitE2EE`: `e2ee key has wrong length`, `setSharedKey failed`, `frame cryptor provider failed`; shared core on Android prints `[NEXUS] вЂ¦` |
| Server | call row status/end_reason; `call_participants` rows metadata only; LiveKit room name = call id; room participants в‰¤ 2 for the two participants; no `livekit` credential in `device_outbox` call events; no JWT/NXEK/key in DB or API/LiveKit logs |

> Note: the `dist/` Android APK (build 7, commit `0b2aad9`) predates the
> shared-core call UI; rebuild the APK on CI from the current working tree before
> running the matrix. Record the badge text exactly as rendered, never inferred.

### 9.2 Matrix

Each row has an ID; record ID, timestamp, call_id, both device log snippets and
the diagnostic output. **Do not** paste LiveKit tokens, account tokens or keys
into the record вЂ” paste the call id and the redacted diagnostic JSON.

| ID | Step | iPhone (A) expected | Android (B) expected | Server / capture |
|---|---|---|---|---|
| M1 | Preconditions | Apps signed in; iOS build shows call buttons; `log stream` running | APK installed; call UI present (task-18 wiring in source; rebuild the APK first); `adb logcat` running | `/healthz` 200; `/livekit/` 200; schema 21; two accounts + direct chat |
| M2 | A starts **audio** call to B | UI `outgoing` в†’ `connecting`; CallKit outgoing screen (CXStartCallAction) with peer name; no "connected" state until media+E2EE | incoming call UI rings (CallKit/ConnectionService or in-app + notification); ringing state | `POST /v1/chats/{chat}/calls` 201 with `call_id` + `livekit{url,token,room,identity}`; callee WS receives `call.invite`; invite has no token |
| M3 | B answers | Media connects; peer audio audible; badge flips to E2EE only after SDK confirms; CallKit shows connected at the same moment | Media connects; peer audio audible; E2EE state OK; Android audio route defaults to earpiece (speaker button toggles) | call status `active`; LiveKit room = call id; participants = both device identities; no key/token in DB or logs |
| M4 | Mute / camera / speaker / flip | Mute mutes locally + CallKit mute action stays in sync; speaker/receiver/BT route switches; video: camera publishes, flip works, remote video visible | Same via shared controls; Android video rendered in the call Activity (`SurfaceViewRenderer`), not SwiftUI | `call_participants` unchanged; no SDP/media rows in DB; log markers only state names |
| M5 | B hangs up | UI ended; CallKit ended; history entry | UI ended; foreground service/notification cleaned up | `POST /v1/calls/{id}/end` 200; `call.end` on both WS; ended call mints no fresh token |
| M6 | Reject / cancel / timeout | Reject: A sees declined; cancel while ringing: B stops; 30 s no answer: `missed` | same | statuses `rejected`/`canceled`/`missed`; no media rows |
| M7 | Busy | During M3, a second call attempt returns `409 busy` and does not break the active call | same | `busy` history row, metadata only |
| M8 | **Reconnect** (airplane mode ~10 s on one device) | `connecting`/reconnecting, then media resumes with a **fresh token** from `GET /v1/calls/{id}` and the same key epoch; no new call/invite; CallKit stays in the same call | same; Android service keeps the call alive; no second Activity | fresh LiveKit token (`new iat`) issued on GET; room participants rejoin; log `call media:` absent or a recoverable reason |
| M9 | Lock / background | Lock screen shows the CallKit call; audio continues; unlock returns to call UI | Notification/foreground service keeps the call; audio continues; unlock returns to call Activity | no disconnect on SFU side; call row still `active` |
| M10 | **Wrong-key negative** (debug build with injected wrong call key on one side) | E2EE not confirmed: badge must NOT say E2EE; encryption errors in logs; the call must terminate fail-closed (E2EE confirmation timeout в†’ failure), never fall back to plaintext | `e2ee key has wrong length` / decrypt failures; no room or call ends with reason; no plaintext fallback | no media key/token in DB/logs; server sees only metadata; record the exact failure text |
| M11 | **Epoch rotation** during call (add/remove a device -> MLS commit while active) | Log `call key: peer envelope verified epoch N+1`; short media gap; no plaintext fallback; call stays active or ends with a clear E2EE reason | new key installed via `setE2EEKey` (raw bytes); decrypts again; no restart of the call | no new call row; no key material in DB/logs |
| M12 | No-leak / diagnostic after calls | Device logs contain no key bytes or raw tokens (the `[NEXUS]` lines carry only reasons/epochs) | Same (`adb logcat` scan) | Run `diagnose-mobile-call.ps1` (В§14): token claims/HMAC, room participants, DB schema/values, log scan вЂ” all PASS or documented SKIP |
| M13 | Audio interruptions / route | Incoming GSM call or Siri interrupts; call audio pauses/resumes; BT headset connect/disconnect follows route; CallKit remains the audio owner | Audio focus loss/resume (another app plays media); speaker/earpiece behaviour | call stays `active` or ends only when the OS ends it; no crash in logs |
| M14 | Final state | All calls ended; no stale CallKit UI | All calls ended; no stale notification/Activity | `calls` statuses `ended`/`missed`, history correct, LiveKit room empty/gone |

### 9.3 Diagnostic screen / capture worksheet

There is no hidden in-app debug screen to rely on: the "diagnostic screen" here is
the app's call screen plus the operator capture. For each matrix row record:

1. **App-visible values** вЂ” call id (displayed in the call screen/error banner if
   present, else from the API create response), app phase (`outgoing`/`incoming`/
   `connecting`/`active`/`ended`/`failed`), E2EE badge exact text, peer video
   present, mute/camera/speaker/flip state, CallKit state (from the iOS system UI),
   and any error text.
2. **Device log excerpt** вЂ” the `[NEXUS]` / `NexusLiveKit*` lines around the step
   (timestamps aligned to the operator clock). Key material must never appear.
3. **Server snapshot** вЂ” `GET /v1/calls/{id}` as participant, `calls` row,
   `call_participants` rows, `device_outbox` call events, LiveKit room
   participants (via В§14).
4. **Redacted diagnostic JSON** вЂ” attach
   `.tools/call-harness/logs/mobile-call-diagnose.json`.

Commands for the operator seat (one-liners, production):

```powershell
# 0. Server health before the test (read-only)
curl.exe -sS -o NUL -w "/healthz %{http_code}`n" https://nexus.valhalla.zoomix-one.ru/healthz
curl.exe -sS -o NUL -w "/v1/calls/{id} unauth %{http_code}`n" https://nexus.valhalla.zoomix-one.ru/v1/calls/00000000000000000000000000
curl.exe -sS -o NUL -w "/livekit/ %{http_code}`n" https://nexus.valhalla.zoomix-one.ru/livekit/

# 1. After a device call: full token/room/DB/log diagnostics (В§14)
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\diagnose-mobile-call.ps1 `
  -ApiUrl https://nexus.valhalla.zoomix-one.ru -CallId $env:CALL_ID `
  -LiveKitUrl wss://nexus.valhalla.zoomix-one.ru/livekit `
  -LiveKitToken $env:LK_DEVICE_TOKEN -LiveKitApiKey $env:LK_KEY -LiveKitSecret $env:LK_SECRET `
  -AccountToken $env:ACCOUNT_TOKEN -DeviceId $env:DEVICE_ID `
  -Dsn $env:NEXUS_DATABASE_URL -PsqlBin psql `
  -LogPath api.log,livekit.log
```

`LK_DEVICE_TOKEN` is the token the device obtained (take it from a temporary
debug capture; never commit it). All other inputs come from the operator
credentials вЂ” they must never be put on the device.

### 9.4 Server-side checks after the device test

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

A call that connects but has one-way audio is a device/audio-session or firewall
issue, not a signalling one вЂ” compare the LiveKit container logs and the RTC ports
(`7881/tcp`, `3478/udp`, `50000-60000/udp`) from the deployment runbook.

### 9.5 Evidence to keep per matrix run

Device models/OS versions, app build commit + SHA-256, iOS signing method,
network type (Wi-Fi/cellular), LiveKit server version, `docker stats --no-stream`
on the VPS, `iphone-call.log`, `android-call.log`, per-call diagnostic JSON,
DB query outputs, and the filled matrix table (copy it into the release notes
with PASS/FAIL/BLOCKED per row). **A row without the diagnostic JSON is not
evidence.**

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
| harness hangs at `Starting bundled PostgreSQL cluster...` | fixed in this pass (В§15): the script no longer `Start-Process -Wait`s on `pg_ctl` (that waits for the postgres process tree forever on Windows PowerShell 5.1). If you have an older copy, update `scripts/calls/e2e-calls.ps1` |
| `pg_ctl: unrecognized mode of operation "55432"` | fixed in this pass (В§15): PowerShell 5.1 `Start-Process -ArgumentList` dropped the quotes around `-o "-p 55432"`. Update the script or pass `-Dsn` |
| `migration 0001_init.up.sql failed` right after a fresh PostgreSQL start | fixed in this pass (В§15): the harness now waits for `pg_isready` (TCP accept в‰ readiness), and applies migrations from UTF-8 temp files instead of piping strings (PS 5.1 `$OutputEncoding` is us-ascii) |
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

Additional artifacts produced by the mobile QA pass (same git-ignored dir):

| File | Content |
|---|---|
| `mobile-call-core-report.json` | static shared-call-core / mobile-integration verification (В§13) |
| `mobile-call-diagnose.json` | read-only server-side diagnostics for a real device call (В§14) |
| `mobileqa-go-tests.log`, `mobileqa-go-calls-tests.log` | Go full suite + calls-only run (this pass) |
| `mobileqa-cargo-tests.log` | Rust `cargo test -p nexus-crypto --features test-faults --all-targets` (this pass) |
| `mobileqa-e2e-mls.log` | `scripts/e2e-mls.ps1` run (this pass) |
| `mobileqa-e2e-calls-final.console.log` | final full browser E2E run on HEAD `2294e48` (10/10 phases, 231/231 steps, run `20261213T051751-2fd072`) |
| `mobileqa-e2e-calls-run4.console.log` | full green browser E2E run before the shared-core commit (same phase/steps counts) |
| `mobileqa-e2e-calls-nolk.console.log` | `-SkipLiveKit` fallback run after the harness fixes (6 executed, 4 skipped, 0 failed) |
| `mobileqa-e2e-calls*.console.log` (runs 1вЂ“3) | failing/hung attempts that exposed the harness bugs in В§15 |

---

## 13. Mobile shared call-core verification (executed)

This section answers one question without a phone: **does the repository, as it
sits on this checkout, actually wire the media clients to the shared call core
with an explicit call id and E2EE key вЂ” or is E2EE only claimed in docs?** It is
a **source/packaging** verification, not a device test.

Command:

```powershell
node scripts\calls\verify-mobile-call-core.mjs
# JSON only (CI friendly, exits 1 if a requirement is missing):
node scripts\calls\verify-mobile-call-core.mjs --json-only
```

Snapshot verified on commit `2294e48` (all shared core / Android UI / MLS key work is committed; this doc and `dist/` are local):
shared-call-core / MLS-call-key changes):

| File | Change |
|---|---|
| `Package.swift` | new platform-neutral `NexusCallCore` target over `ios/Nexus/CallsCore/**`; `NexusAndroid` depends on it; `Core/CallsClient.swift` moved into `NexusCore` |
| `ios/Nexus/CallsCore/` (new) | `NXCallDomain.swift`, `NXCallPlatform.swift` (media/audio/notifications protocols + `NXCallPlatform.mediaFactory: (String) -> any NXCallMediaClient`), `NXCallE2EE.swift` (key-provider contract), `NXCallTransport.swift`, `NXCallService.swift` (the single state machine), `PlatformIOS/NXCallPlatformIOS.swift` (iOS-only binding, not in the package target) |
| `ios/Nexus/Features/Calls/CallModels.swift`, `CallService.swift` | deleted (moved into the shared core вЂ” no second copy) |
| `ios/Nexus/Core/CallsClient.swift` | REST transport shared with Android |
| `ios/project.yml` | `SWIFT_ACTIVE_COMPILATION_CONDITIONS = NEXUS_IOS_APP` (Xcode-only platform binding) |
| `crates/nexus-crypto/src/call.rs`, `tests/call_keys.rs` | MLS call-key lifecycle + negatives (see В§16 result and [E2EE.md](E2EE.md)) |

Last executed result (`.tools/call-harness/logs/mobile-call-core-report.json` on
the stage-12 tree, 2026-12-13, after task-22/23/24/25 changes landed and all four
agents reported completed): **45 checks PASS, 0 FAIL, 0 INFO**. Grouped:

| Group | Pass | Fail | What was proven |
|---|---|---|---|
| `core.*` | 8 | 0 | `NexusCallCore` target exists; Android depends on it; `CallsClient` shared; domain/platform/E2EE/transport/service all in the shared target; no Apple-only file in it; exactly one `NXCallService`, one phase enum, one media protocol |
| `media.*` | 4 | 0 | `NXCallMediaClient.connect(url:token:videoEnabled:callID:e2eeKey:)`; factory keyed by `callID`; `updateE2EEKey` rotation in the contract |
| `service.*` | 8 | 0 | service calls `mediaFactory(callID)` and `connect(..., callID: callID, e2eeKey: key)`; nil key в†’ `mediaFailure` (fail closed); active phase gated on SDK-confirmed E2EE; key retirement; envelope handshake present; no direct networking in the state machine |
| `e2ee.*` | 3 | 0 | no key logging in Swift/Kotlin; `CryptoBridge` exposes export/envelope/accept/retire + `NXCallKeyProviding`; **`MLSChat` routes `NXEK` call-key envelopes out of the chat message stream before the JSON/UTF-8 branch (was INFO, now PASS)** |
| `ios.*` | 4 | 0 | iOS binds `NXLiveKitNativeClient`/`NXUnavailableLiveKitClient` to the shared media protocol, `NXCallAudioSession` to the audio protocol, `NXCallKitManager` to notifications; factory `make(callID:)`; app attaches the service with the MLS key provider; call UI drives `NXCallService.shared` |
| `android.*` | 16 | 0 | Kotlin bridge is real and fail-closed (callID + base64url key validation, 32-byte check before room creation, `setE2EEKey` rotation, Activity handoff, KeyProvider options matching iOS, SurfaceViewRenderer video); `AndroidLiveKitCallClient` now conforms to `NXCallMediaClient`, connects with `callID` + key, launches the real bridge and maps room events to the **shared** `NXCallMediaState`/`NXCallE2EEState`; Android UI starts calls via `NXCallService.shared.startCall`, the app attaches the shared service with `NXCallPlatform`/MLS key provider, and an incoming/active call surface exists вЂ” no second state machine |
| `artifacts.*` | 2 | 0 | `dist/` APK contains `liblivekit_ffi.so`, `liblkjingle_peerconnection_so.so`, `libnexus_crypto.so`, `libNexusAndroid.so` and the `LiveKitBridge`/`LiveKitCallActivity`/`LiveKitE2EE` class markers; IPA contains `LiveKitWebRTC.framework`, `RustLiveKitFFI.framework` and the `NXCallService`/`NXLiveKitNativeClient`/`NXCallKitManager`/`BaseKeyProvider` symbols. **Both artifacts predate the task-18/20 wiring** вЂ” rebuild on CI before device tests |

**Verdict.** The shared-core requirement is satisfied in source **for both
platforms**: one `NXCallService` state machine, one media-client protocol with an
explicit `callID` and raw 32-byte MLS key, fail-closed E2EE gates, and real
LiveKit/CallKit/AVAudioSession (iOS) and Kotlin LiveKit bridge (Android)
implementations bound to it. The verifier exits 0.

**Caveat.** This is still source/packaging proof only. The Android APK/IPA in
`dist/` were built before this wiring, so the currently downloadable APK cannot
run the new Android call flow вЂ” CI must produce new artifacts. Nothing below
proves device behaviour; that stays **BLOCKED** (В§8, В§9).
**What this does not prove.** No device, audio session, CallKit window, camera,
network or cross-device key agreement was exercised. Those remain **BLOCKED**
(В§8) and are covered by the matrix in В§9.

---

## 14. Diagnostic runbook for a real device call

`scripts/calls/diagnose-mobile-call.ps1` is a read-only post-run diagnostic for
one real call. It never places calls and never prints secrets; run it from the
operator seat after (or during) a matrix row and keep
`mobile-call-diagnose.json` as the row evidence.

What it checks, and why each check exists:

| Check id | Verifies | Failure means |
|---|---|---|
| `token.*` | JWT shape/alg, claims (`iss`, `sub`, `video.room`, `roomJoin`, grants), `exp-iat = 600`, validity window, HMAC with the LiveKit API secret, secret not embedded | server token bug/tampering вЂ” not a device bug |
| `api.*` | participant `GET /v1/calls/{id}` returns this call, `livekit.room = call id`, `livekit.identity = device`, no `NXEK`; unauthenticated request is 401/403 | API/authorization regression |
| `room.participants` | LiveKit `RoomService.ListRooms`/`ListParticipants` (short-lived `roomList` admin token): room named after the call id, в‰¤ 2 participants, expected device identities present | room leak/extra participant or wrong LiveKit instance; SKIPPED when the Twirp HTTP path is not exposed from the workstation or the room is already gone |
| `db.schema` | `calls`/`call_participants` columns contain no `media/key/secret/token/sdp/candidate/recording/blob/payload/cipher` | schema stores media material (hard fail) |
| `db.metadata` | no JWT-shaped values in `calls`/`call_participants`/`messages`, no `NXEK` | key/token material stored in DB |
| `db.outbox` | no `device_outbox` `call.*` event payload containing `livekit`; prints call-row status distribution | signalling events leak credentials |
| `logs.hygiene` | given API/LiveKit/device log files contain no LiveKit secret, no JWT, no `NXEK`, no `call_key=...` assignment | secret material in logs |

Executed self-tests on this host (same script, local harness key/DB/logs вЂ” not
production): **positive run 14 PASS / 0 FAIL / 2 SKIPPED** (no participant token
and no LiveKit admin room query were supplied; the local SFU was stopped after
the browser run), **negative run with a tampered token + wrong call id: 2 FAIL,
exit 1**, and **negative run against a log file that intentionally contains a
raw JWT: 1 FAIL, exit 1**. So the checks fire on real bad input rather than being
decorative.

Production usage (see the matrix commands in В§9.3):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\diagnose-mobile-call.ps1 `
  -ApiUrl https://nexus.valhalla.zoomix-one.ru -CallId $CALL_ID `
  -LiveKitUrl wss://nexus.valhalla.zoomix-one.ru/livekit `
  -LiveKitToken $DEVICE_TOKEN -LiveKitApiKey $LK_KEY -LiveKitSecret $LK_SECRET `
  -AccountToken $ACCOUNT_TOKEN -DeviceId $DEVICE_ID `
  -Dsn $env:NEXUS_DATABASE_URL -PsqlBin psql -LogPath api.log,livekit.log
```

Read-only probe executed against production during this pass (no credentials):
`GET /healthz` в†’ 200 `{"status":"ok"}`; unauth `GET /v1/calls/000вЂ¦` в†’ 401;
`GET /livekit/` в†’ 200 `OK`. No call was created on production.

---

## 15. Harness hardening in this QA pass

The browser harness had never actually started PostgreSQL itself on this host
(previously it was already running), so its "cold start" path carried latent
Windows PowerShell 5.1 bugs. All four are fixed in
`scripts/calls/e2e-calls.ps1`; the evidence is the run sequence in
`.tools/call-harness/logs/mobileqa-e2e-calls*.console.log` (runs 1вЂ“3 fail/hang
for the reason below, run 4 is green).

| # | Symptom | Root cause | Fix |
|---|---|---|---|
| 1 | `pg_ctl: unrecognized mode of operation "55432"` | PowerShell 5.1 `Start-Process -ArgumentList <array>` joins elements with spaces without quoting, so `-o "-p 55432"` became `-o -p 55432` | pass one correctly quoted argument line |
| 2 | harness hangs forever after `Starting bundled PostgreSQL cluster...` | `Start-Process -Wait` waits for the whole **process tree**; `pg_ctl` leaves the postgres server running as a descendant | start `pg_ctl` without `-Wait`, poll for readiness |
| 3 | `migration 0001_init.up.sql failed` on a fresh cluster | a TCP connect succeeds while postmaster is still in recovery (`the database system is starting up`); the resulting psql errors were swallowed by `2>$null` | wait for `pg_isready` (`Wait-PostgresReady`) before touching databases; check `DROP/CREATE DATABASE` exit codes loudly |
| 4 | UTF-8 migrations corrupted when piped | Windows PowerShell 5.1 `$OutputEncoding` is us-ascii in a `powershell -File` host; later migrations contain non-ASCII comments | write the goose Up section to a UTF-8 temp file and `psql -f <file>` (encoding handled by psql, not PowerShell) |

Operational nuance: when the harness is launched inside a Windows **job object**
that kills the tree on close (as some CI runners do), the PostgreSQL it spawns
belongs to that job and dies with it. For long-lived reuse start PostgreSQL
outside the harness first (as this pass did for re-runs); the harness detects a
running cluster and leaves it alone.

---

## 16. Executed-vs-skipped summary for the previous (task-21) QA pass

> Historical pass on HEAD `2294e48`. The current stage-12 pass (NXEK routing,
> peer-confirmed E2EE, rotation/retire/reconnect) is in В§17 below.

| Area | Status | Evidence |
|---|---|---|
| Browser two-client E2E (real LiveKit, real browsers, MLS E2EE, wrong-key, reconnect, token enforcement, no-leak) | **EXECUTED PASS** вЂ” 10/10 phases, 231/231 steps, run `20261213T044831-94be9c` | `two-client-calls-report.json`, `mobileqa-e2e-calls-run4.console.log` |
| Go unit/integration tests | **EXECUTED** вЂ” all packages PASS except `internal/email` (Windows file-mode assertion, unrelated, pre-existing) | `mobileqa-go-tests.log` |
| Go calls/LiveKit/signalling tests | **EXECUTED PASS** вЂ” 8/8 (`TestLiveKitTokenClaims`, `TestLiveKitSessionShape`, `TestLiveKitConfigFromEnv`, `TestCallSignalingLifecycle`, `TestCallRejectCancelHistoryAndAuthorization`, `TestCallRingingTimeout`, `TestCallRequiresLiveKitConfiguration`, `TestCallConcurrentBusyIsAtomic`) | `mobileqa-go-calls-tests.log` |
| Rust `nexus-crypto` tests | **EXECUTED PASS** вЂ” 85 passed, 0 failed (incl. 25 MLS call-key lifecycle tests) | `mobileqa-cargo-tests.log` |
| Existing MLS two-client harness | **EXECUTED PASS** вЂ” 5/5 `TestE2E*` PASS | `mobileqa-e2e-mls.log`, `.tools/e2e-mls.log` |
| Production API/LiveKit health | **EXECUTED** вЂ” healthz 200, unauth calls 401, `/livekit/` 200 (read-only) | this document В§13/В§14 |
| Mobile build artifacts | **EXECUTED** вЂ” hashes match `dist/SHA256SUMS.txt`; LiveKit/E2EE payload present in APK/IPA | `mobile-call-core-report.json` (`artifacts.*`) |
| Shared call core + iOS binding | **EXECUTED PASS** вЂ” source/packaging static verification | `mobile-call-core-report.json` |
| Android shared-call flow | **EXECUTED PASS (source)** — adapter conformance, callID+key connect, UI startCall/app attach/incoming surface, single shared state (task-18 landed; see В§13) | `mobile-call-core-report.json` (`android.*` 16/16 PASS) |
| Physical iOS/Android call (audio/video/CallKit/PushKit/E2EE/router) | **BLOCKED** вЂ” no devices, Xcode, Android SDK, Apple/Google credentials | В§8, В§9 matrix |
| Device-to-device E2EE media | **BLOCKED** вЂ” no devices; only the browser mechanism is proven | В§8, В§9 |

---

## 17. Stage-12 NXEK / peer-confirmed E2EE verification (this QA pass)

Stage 12 wired the call-key handshake into the real chat clients: the v1 `NXEK`
control envelope travels as the plaintext of an MLS application message, the
chat layer routes it to the call layer **before** the JSON/UTF-8 branch, and the
shared call core opens `isE2EE` / the `active` phase only after the peer
envelope for the installed epoch has been verified **and** the media SDK reports
E2EE active. This section records what was executed on this host for that work,
what was only source-verified, and what remains BLOCKED.

An important honesty note up front: **there is no Swift or Kotlin toolchain,
Xcode, Android SDK, physical phone or Apple/Google credential on this host.**
The static verifier and the Linux Swift 6.1 typecheck written by the
implementation agent are source-level evidence; the Swift/Kotlin unit tests are
compiled and executed by the iOS CI workflow, and real device behaviour remains
**BLOCKED** (В§8, В§9). The browser two-client E2E proves the server/media-plane
mechanism, not a phone.

### 17.1 What was verified and how

```powershell
# One-shot stage-12 QA: static verifier + Rust (both variants) + Go internal/mvp
# + MLS E2E + browser calls E2E + read-only DB/REST/log hygiene diagnostic.
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-stage12.ps1 `
  -CargoTargetDir .tools\stage12-qa\cargo-target `
  -ReportDir .tools\call-harness\logs\stage12

# Static NXEK/E2EE source verifier alone (CI friendly; exits 1 on FAIL):
node scripts\calls\verify-stage12-e2ee.mjs
node scripts\calls\verify-stage12-e2ee.mjs --json-only
```

The orchestrator writes `stage12-summary.json` with one row per phase and the
status `EXECUTED_PASS` / `EXECUTED_FAIL` / `SKIPPED` / `BLOCKED`. A skipped or
blocked row is **never** counted as a pass; if anything could not run, the final
line says `EXECUTED_PASS_WITH_SKIPS` and lists the exact blocker. `-RequireAll`
turns any skip into a failure.

Tree this pass verified (uncommitted on top of `release-alpha` @ `560284d`, by
the four stage-12 agents; `git status`):

- `M ios/Nexus/Core/MLSChat.swift` (NXEK routing, send path, epoch hooks)
- `M ios/Nexus/CallsCore/NXCallService.swift`, `NXCallE2EE.swift`, `NXCallPlatform.swift`
  (peer-confirmed gate, early-envelope queue, rotation, timeout, retire)
- `M ios/Nexus/App/NexusApp.swift` (provider + `callKeySender` wiring, app-side NXEK routing, epoch notifications)
- `M ios/Tests/CallTests.swift` (15 new lifecycle tests; 48 total)
- `M Sources/NexusAndroid/{Session,AndroidCallCenter,AndroidCallPlatform,NexusAndroidApp,AndroidCallScreen}.swift`
  (Android `callKeySender`, live call-chat routing into the shared `MLSChat`, E2EE UI gate)
- `?? ios/Tests/MLSChatRoutingTests.swift` (9 tests), `?? ios/Tests/CallE2EEProviderTests.swift` (5 tests)
- `?? scripts/calls/verify-stage12-e2ee.mjs`, `?? scripts/calls/e2e-stage12.ps1`, `M docs/calls/TESTING.md` (this QA pass)
- No Go/Rust product source changed by stage 12 (`crates/`, `internal/` untouched).

Static verifier scope: `MLSChat`, the shared call core, `CryptoBridge`, the iOS
app wiring, the Android/Skip session/call-center/platform wiring, the Kotlin
bridge, the Rust core, `ios/Tests/**` and the iOS CI wiring. It checks the
required behaviour (not just identifier presence), with the important ones:

- routing happens **before** the chat JSON/UTF-8 branch, on the iOS history
  decrypt path, the iOS live decrypt path, and the Android live call-chat path;
- the envelope is filtered from history/UI/cache regardless of the handler's
  result (valid NXEK and malformed NXEK-magic both return "consumed, not chat");
- the gate needs `sdkE2EEConfirmed` **and** `confirmedPeerE2EEKeyEpoch == installedE2EEKeyEpoch`;
  a merely installed key never sets `isE2EE`;
- wrong call/group, stale epoch, duplicate, early envelope, provider rejection,
  SDK failure, rotation success/failure, retire on every terminal path and
  reconnect re-derive/resend are explicit, bounded, fail-closed code paths;
- no envelope/key bytes in Swift/Kotlin log calls, UI state, persistence, REST/WS
  payloads or server code (the Go server has no NXEK/key knowledge at all).

### 17.2 Results on the final stage-12 tree

| Phase | Result | Evidence (git-ignored `.tools/`) |
|---|---|---|
| Static NXEK/E2EE source verifier | **28 PASS, 0 FAIL, 3 INFO/BLOCKED** | `logs/stage12/stage12-e2ee-report.json` |
| Rust crypto suite, CI variant (`--features test-faults --all-targets`) | **EXECUTED PASS вЂ” 85 passed, 0 failed, 0 ignored** | `logs/stage12/phase-rust-feature.log` |
| Rust crypto suite, plain variant (`--all-targets`) | **EXECUTED PASS вЂ” 83 passed, 0 failed, 0 ignored** | `logs/stage12/phase-rust-plain.log` |
| Go `internal/mvp` (calls, LiveKit tokens, signalling, WS, server surface) | **EXECUTED PASS вЂ” 99 passed, 0 failed, 0 skipped** | `logs/stage12/phase-go-mvp.log` |
| MLS two-client E2E harness (`scripts/e2e-mls.ps1`, real HTTP+WS+PostgreSQL) | **EXECUTED PASS вЂ” 5/5 `TestE2E*`** | `logs/stage12/phase-mls-e2e.log` |
| Browser two-client calls E2E (real LiveKit, real browsers, real MLS-derived E2EE media) | **EXECUTED PASS вЂ” 10/10 phases, 231/231 steps, 0 failed, 0 skipped**; run `20261213T094042-4336c5`; the no-leak phase's 10/10 steps EXECUTED | `logs/stage12/browser/two-client-calls-report.json`, `phase-browser-e2e.log` |
| Read-only DB/REST/WS/log hygiene diagnostic (post-browser-run artefacts) | **EXECUTED PASS вЂ” 4 PASS, 0 FAIL, 4 SKIPPED**: `db.schema`, `db.metadata`, `db.outbox`, `logs.hygiene` PASS; `token.*`, `api.*`, `room.participants` SKIPPED (no captured device token / live room on this host) | `logs/stage12/mobile-call-diagnose.json`, `phase-diagnose.log` |
| Static mobile call-core verifier (`verify-mobile-call-core.mjs`) | **EXECUTED PASS вЂ” 45/45 checks, 0 FAIL, 0 INFO** (NXEK routing check moved from INFO to PASS) | `logs/mobile-call-core-report.json` |
| Swift unit tests `ios/Tests/**` (48 `CallTests` + 9 `MLSChatRoutingTests` + 5 `CallE2EEProviderTests` cases) | **NOT EXECUTED on this host вЂ” BLOCKED** (no Swift/xcodebuild). The tests are wired into `NexusTests` (`ios/project.yml sources: [Tests]`) and iOS CI runs `xcodebuild build-for-testing` + `xcodebuild test-without-building`; the implementation agent's one-module Linux Swift 6.1 typecheck of core+tests exited 0 (`.tools/e2elifecycle/EVIDENCE.md`) вЂ” source-level, not CI runtime | `.github/workflows/ios-unsigned-ipa.yml`; `.tools/e2elifecycle/typecheck-*.log` |
| Physical iOS/Android call (audio/video/CallKit/E2EE, two devices) | **BLOCKED** вЂ” see В§17.6 | вЂ” |

The 3 INFO/BLOCKED rows in the static verifier are exactly: Swift/Kotlin unit
tests not executed locally, physical-device behaviour, and the hand-off of the
runtime phases to the orchestrator. They are reported as INFO/BLOCKED вЂ” never
as PASS.

### 17.3 83 vs 85 Rust test count explained

Both counts are real and both are green; they are different commands:

| Command | Tests | Result |
|---|---|---|
| `cargo test -p nexus-crypto --all-targets` | **83** | 83 passed, 0 failed |
| `cargo test -p nexus-crypto --features test-faults --all-targets` (CI) | **85** | 85 passed, 0 failed |

The two extra tests are the fault-injection cases in
`crates/nexus-crypto/tests/persistence.rs`, each gated by
`#[cfg(feature = "test-faults")]`:
`failed_commit_rolls_back_encrypt` and
`failed_commit_rolls_back_process_and_retry_succeeds`. There is **no failing
test and no code defect** behind the "83 vs 85" number.

A separate earlier observation was `cargo test ... --features test-faults
--all-targets` exiting non-zero with *all visible test binaries ok*. That was an
environment failure, not a test failure: the shared `target/` directory was on a
nearly-full disk while several agents built concurrently, and `rustc` failed to
allocate/write the `nexus_crypto` archive (`Недостаточно места` / `os error
112`, `memory allocation ... failed`) and crashed before the test binaries ran,
so the remaining targets reported invalid metadata. Re-running on a freed disk
with an isolated `CARGO_TARGET_DIR` produced the **85/85** result above; the
full log is `logs/stage12/phase-rust-feature.log`. No test names failed.

### 17.4 Behaviour matrix: what proves stage 12 on this host

Legend: **STATIC PASS** = source-level check in
`scripts/calls/verify-stage12-e2ee.mjs` (executable, exit 1 on FAIL);
**CI-GATED** = XCTest case exists in `ios/Tests/**` and is compiled/run by iOS
CI, not executed on this host; **RUNTIME** = executed on this host.

| Requirement | Static check(s) | Test / runtime evidence | Status |
|---|---|---|---|
| NXEK send: raw v1 envelope encrypted into `type: mls_application`, once per epoch, errors terminal | `nxek.send_api`, `nxek.send_once`, `nxek.sender_ios`, `nxek.sender_android` | `testEnvelopeIsSentOnceAndGateStaysClosed`, `testEnvelopeSenderFailureEndsCall` (CI-GATED) | STATIC PASS + CI-GATED |
| NXEK receive: routed after MLS decrypt and before chat JSON/UTF-8 on iOS history, iOS live and Android live paths | `nxek.receive_ios`, `nxek.receive_android`, `nxek.route_filter` | `MLSChatRoutingTests.testEnvelopeIsRoutedWithParsedHeaderAndNeverFallsThroughToChat` etc. (CI-GATED) | STATIC PASS + CI-GATED |
| Envelope never appears in history/UI/cache | `history.nxek_not_message`, `history.no_envelope_state` | `testMalformedNxekPlaintextIsDroppedNotRenderedAsText`; browser no-leak phase confirms the server only ever holds opaque MLS ciphertext | STATIC PASS + RUNTIME (server/transport) |
| Peer gate mandatory (SDK-confirmed E2EE **and** verified peer envelope for the installed epoch; key alone is not E2EE) | `gate.peer_mandatory`, `gate.timeouts`, `gate.sdk_failure` | `testGateBlocksActiveUntilSDKConfirmsE2EE`, `testLegacyKeyProviderCannotPassPeerGate`, `testHandshakeTimeoutFailsClosedAndRetiresKey` | STATIC PASS + CI-GATED |
| Wrong call / wrong group envelope rejected and filtered | `envelope.binding` | `testWrongCallAndGroupEnvelopesAreRejected` | STATIC PASS + CI-GATED |
| Stale epoch rejected; newer epoch triggers rotation; duplicate idempotent; early envelope bounded/TTL and drained at session start | `envelope.epochs`, `envelope.early_queue`, `envelope.bounded_retry` | `testStaleEpochEnvelopeIsRejected`, `testDuplicatePeerEnvelopeIsIdempotent`, `testEarlyPeerEnvelopeIsQueuedAndDrainedOnSessionStart`, `testAcceptEpochMismatchFailsClosed` | STATIC PASS + CI-GATED |
| SDK failure gate (E2EE failed/inactive closes the gate; call ends fail-closed, no plaintext fallback) | `gate.sdk_failure`, `gate.peer_mandatory` | `testE2EEFailureFromSDKEndsCall`, `testMissingE2EEKeyFailsClosedAndNeverConnects` | STATIC PASS + CI-GATED |
| Rotation success/failure: re-export, re-send, `media.updateE2EEKey`, peer re-confirmation; SDK/peer failure terminal | `rotation.hooks`, `rotation.rekey_media` | `testEpochRotationUpdatesMediaKeyAndReconfirms`, `testRotationFailureEndsCallWithoutStaleKey`, `testRotationTimeoutFailsCall` | STATIC PASS + CI-GATED |
| Retire key on every terminal transition (hangup/reject/cancel/timeout/failure/dismiss/detach), one shared path on both platforms | `retire.terminal` | `testHangupRetiresCallKey`, `testRejectIncomingRetiresCallKey`, `testHandshakeTimeoutFailsClosedAndRetiresKey` | STATIC PASS + CI-GATED |
| Reconnect / foreground: re-derive current epoch, resend envelope idempotently, never confirm stale key | `reconnect.no_stale` | `ensureE2EEHandshake()` path; `testStaleEpochEnvelopeIsRejected`; Rust `reconnect_after_missed_commit_rotates_and_old_envelope_stays_stale` (RUNTIME) | STATIC PASS + RUNTIME (Rust) + CI-GATED |
| No key/plaintext in DB/REST/WS/logs | `leak.no_key_logs`, `leak.no_key_state`, `leak.opaque_transport` | Rust `call_key_never_reaches_logs_state_or_backend_metadata` (RUNTIME); browser no-leak phase 10/10 steps (RUNTIME); diagnose `db.*` + `logs.hygiene` PASS (RUNTIME) | STATIC PASS + RUNTIME |
| Call UI claims E2EE only from the service-gated state | `ui.gate_only` | `testCallKitConnectedOnlyAfterMediaAndE2EE`; Android screen reads `session.isE2EE` | STATIC PASS + CI-GATED |
| Cross-device E2EE media, CallKit, device audio routing | вЂ” | вЂ” | **BLOCKED** (no devices) |

### 17.5 Harness fix in this pass (flaky no-LiveKit control check)

The browser harness runs a small pre-phase fail-closed control
(`scripts/calls/no-livekit-check.mjs`) against an API instance started without
LiveKit configuration. On one full stage-12 orchestration run that control
check's Node process crashed **after** writing a valid all-PASS result:

```
Assertion failed: !(handle->flags & UV_HANDLE_CLOSING), file src\win\async.c, line 94
FAIL: no-livekit check failed (exit -1073740791)
```

The crash was in `process.exit()` racing libuv's async-close bookkeeping on
Windows with a piped stdout вЂ” the six fail-closed checks themselves had already
passed and `no-livekit-check.json` was valid (`"ok": true`). The main two-client
driver in the same run was also green (10/10 phases, 231/231 steps). The fix is
in `scripts/calls/no-livekit-check.mjs`: report the verdict through
`process.exitCode` and let the event loop drain instead of forcing
`process.exit()`. After the fix a full harness run finished with exit code 0
(`20261213T093136-02a1e9`), and the next orchestrator run passed the browser
phase. No test assertion was weakened or skipped by this change.

### 17.6 Exact blockers (not covered on this host)

- **Physical iPhones/Android phones:** no audio/video call, no CallKit/PushKit,
  no AVAudioSession routing, no camera/mic, no cross-device MLS handshake; no
  device can be claimed as proof. Two-device matrix: В§9.
- **No Xcode / macOS / iOS simulator / Android SDK / emulator:** the iOS app
  target, LiveKit/CallKit frameworks and the Skip/Kotlin Android build cannot be
  compiled here; `xcodebuild test` is CI-only. The Swift 6.1 typecheck that was
  done is a one-module Linux approximation (source-level).
- **No signed build / no Apple or Google credentials:** no APNs/FCM delivery, no
  TestFlight/Play installs.
- **No production call / no captured device token:** the diagnostic's REST
  token/api/room checks SKIPPED for exactly this reason (DB and log hygiene ran).
- **Android background incoming calls** (FCM client) are not implemented; the
  call works only while the app process/WS is alive. Server-side FCM plumbing
  exists but stays disabled without credentials.

Residual implementation risks documented by the Android agent (not device-proof,
MVP limitations): the base64url key string used for the Swift-to-Kotlin hop
necessarily lives briefly in Java memory as an `Immutable String` (not
zeroizable; not logged; documented in `docs/calls/E2EE.md` В§7.2/В§7.3); live
decrypt during a call caches decrypted chat messages in memory, and if the
process is killed before the next history load those messages cannot be
re-decrypted (MLS replay); Android incoming calls in the background need the
missing FCM client.

### 17.7 Artifacts produced by this pass

All under the git-ignored `.tools/` tree:

| Path | Content |
|---|---|
| `.tools/call-harness/logs/stage12/stage12-summary.json` | orchestrator verdict + one row per phase |
| `.tools/call-harness/logs/stage12/stage12-e2ee-report.json` | static NXEK/E2EE verifier report (28/0/3) |
| `.tools/call-harness/logs/stage12/phase-rust-feature.log`, `phase-rust-plain.log` | full cargo logs (83/85 explanation) |
| `.tools/call-harness/logs/stage12/phase-go-mvp.log` | `go test ./internal/mvp -v` |
| `.tools/call-harness/logs/stage12/phase-mls-e2e.log` | MLS two-client harness |
| `.tools/call-harness/logs/stage12/browser/` | browser E2E: `two-client-calls-report.json`, per-page console logs, API/SFU logs |
| `.tools/call-harness/logs/stage12/mobile-call-diagnose.json` | DB/REST/log hygiene diagnostic |
| `.tools/e2elifecycle/EVIDENCE.md`, `typecheck-core.log`, `typecheck-tests.log` | implementation agent's Linux Swift 6.1 typecheck (source-level) |

### 17.8 Open documentation follow-up (outside this task's write scope)

`docs/calls/E2EE.md` В§7.5 and В§8.3 still describe the `MLSChat` NXEK routing,
the peer-confirmed activation gate and `retire_call_key` as missing, and its
В§8.1 wording around 83/85 is easy to misread. The code now implements them (see
this section, `stage12-e2ee-report.json`). `E2EE.md` should be updated to match
reality; this QA task's write scope is `scripts/calls/**` + this file only.

### 17.9 Pre-existing unrelated flake found during this QA pass (not stage 12)

The `internal/mvp` suite contains a timing-sensitive test that is **not**
related to stage 12 (`internal/` and `crates/` were not touched by the stage-12
commit at all): `TestConcurrentRegistrationsSameEmail`
(`internal/mvp/registration_test.go`). Under load the losing concurrent verify
can return HTTP `410 already_used` ("this registration is already complete")
instead of the expected `409 email_taken`, which fails the assertion.

- Repro (dedicated migrated test DB; the tests truncate it):
  `go test ./internal/mvp -run TestConcurrentRegistrationsSameEmail -count=12 -v`
  → observed **3 failures / 12 runs** on this host (2026-12-13); the same test
  passed in the full-suite runs otherwise.
- Impact: the first `go.mvp` phase of one orchestration run failed on this test
  only (98 passed / 1 failed, `phase-go-mvp.log`). The orchestrator retries the
  suite once by default (`-GoRetries 1`) and records **every** attempt
  (`attempts` in `stage12-summary.json`); the phase passes only when a full
  re-run passes, and a first-attempt flake stays visible in the summary/logs.
- This is a pre-existing product/test concurrency race in the registration
  verify path (a `410 already_used` can win over the intended `409
  email_taken` under concurrent requests), **not** an E2EE/calls regression and
  **not** part of the stage-12 acceptance criteria. It should be fixed by the
  backend owner and the test made deterministic; it is reported here rather
  than hidden.

## 18. Stage-15 independent end-to-end QA (this QA pass)

Stage 15 is the first pass whose acceptance criteria are **recipient-relative
call identity**, a **full E2EE-handshake evidence matrix**, and **message
delivery at the protocol level** (group/commit/application ordering, offline,
reconnect, duplicate, REST recovery, unread/read persistence) rather than only
static contracts. This section is the independent QA record: it lists the exact
commands, the real stack that was executed, the matrix of executed vs skipped
rows, and the rows that remain **BLOCKED** on this host. No physical device is
claimed anywhere in this section; the browser/media-plane evidence is not device
proof.

### 18.1 What this pass was asked to verify

| # | Requirement | Harness / evidence |
|---|---|---|
| A | Backend call identity: two accounts A/B, two devices each, distinct username/display/avatar/verified; `call.invite/accept/reject/cancel/end` payload `Peer` relative to every recipient (A peers B, B peers A, both devices, never self for the callee); real API + WS + DB | `scripts/calls/stage15/verify-call-identity.mjs` (REST, real `/v1/ws`, `device_outbox` rows in PostgreSQL) |
| B | E2EE handshake matrix with two independent MLS clients and two call sides: call created/invite/accept, group/epoch, key export, NXEK sent/delivered, MLS decrypt, peer verify, SDK E2EE, gate; cause classes; no stubbed media | `scripts/calls/stage15/verify-message-delivery.mjs` (protocol NXEK + real MLS decrypt), `scripts/calls/e2e-calls.ps1` (real LiveKit + real Chromium E2EE media), `scripts/calls/verify-stage12-e2ee.mjs` (gate/NXEK source contract), CI-gated Swift tests; aggregated by `scripts/calls/stage15/build-e2ee-matrix.mjs` |
| C | Message delivery at protocol level: new vs existing MLS group, commit+application, offline, reconnect, duplicate, REST recovery, DESC history ordering, recipient decrypts the original text, unread after open/restart, read cursor, NXEK/commit not unread | `scripts/calls/stage15/verify-message-delivery.mjs` (real API/WS/PostgreSQL + two independent real MLS clients; then an **API process restart** and a resume pass) |
| D | Toolchain: Rust tests, Go `internal/mvp`, Go `internal/poc/delivery`, MLS E2E, browser E2E, iOS/Android CI for the final SHA. SKIPPED is never PASS | `scripts/calls/stage15/e2e-stage15.ps1` (one row per phase, exact blocker) |
| E | Exact iPhone/Android two-device matrix with BLOCKED rows; no fake device claims | §18.7 below |

### 18.2 Exact commands

Everything runs from the repository root on Windows (PowerShell 7 or 5.1).
Scripts and this document are left **uncommitted** by the QA pass.

```powershell
# One-shot stage-15 QA (real PG/API/WS/MLS/LiveKit/browser + CI evidence).
# The lead dispatches the ios-unsigned-ipa / android-apk workflows; this script
# only reads the runs that exist for the exact final SHA.
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\stage15\e2e-stage15.ps1 `
  -CiSha <final-40-hex-sha> -CiWaitMinutes 120

# Fast local pass without the heavy browser/CI phases (still runs Rust, Go, MLS,
# identity and message phases):
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\stage15\e2e-stage15.ps1 `
  -SkipBrowser -SkipCi

# Individual stages (each writes its own JSON report; exit 1 on any FAIL):
node scripts\calls\stage15\verify-call-identity.mjs `
  --api http://127.0.0.1:18093 --mail-dir .tools/call-harness/stage15/mail-id `
  --psql .tools\pg\dist\pgsql\bin\psql.exe `
  --dsn "postgres://postgres@127.0.0.1:55432/nexus_stage15_identity?sslmode=disable" `
  --report-dir .tools\call-harness\logs\stage15\identity

node scripts\calls\stage15\verify-message-delivery.mjs `
  --api http://127.0.0.1:18093 --mail-dir .tools/call-harness/stage15/mail-msg `
  --psql .tools\pg\dist\pgsql\bin\psql.exe `
  --dsn "postgres://postgres@127.0.0.1:55432/nexus_stage15_msg?sslmode=disable" `
  --cli .tools\stage15\cargo-target\debug\nexus-crypto-cli.exe `
  --probe .tools\stage15\cargo-target\debug\stage15-probe.exe `
  --report-dir .tools\call-harness\logs\stage15\message `
  --api-log .tools\call-harness\logs\stage15\api-msg1.out.log
# ... then restart the API process on the same DB/port and run the resume pass:
node scripts\calls\stage15\verify-message-delivery.mjs `
  --api http://127.0.0.1:18093 --psql ... --dsn ... --cli ... --probe ... `
  --report-dir .tools\call-harness\logs\stage15\message-restart `
  --report-name stage15-message-restart `
  --resume .tools\call-harness\logs\stage15\message\stage15-message-resume.json

# E2EE matrix only (reads the reports above; exits 1 on FAIL, 2 when evidence is
# missing - a skipped row is never a pass):
node scripts\calls\stage15\build-e2ee-matrix.mjs --report-dir .tools\call-harness\logs\stage15
```

The orchestrator writes `stage15-summary.json` (one row per phase),
`stage15-executed-vs-skipped.md`, and per-phase logs/reports under the report
dir (default `.tools/call-harness/logs/stage15`, git-ignored).

### 18.3 Harnesses added by this pass

All new files live under `scripts/calls/stage15/` (QA-only; product source is
not edited):

| File | What it does |
|---|---|
| `verify-call-identity.mjs` | Registers two accounts, logs in two devices per account, gives them distinct username/display/avatar/verified profiles, creates a real direct chat, and runs invite/accept/end/reject/cancel/replay/history. For **every** event it asserts, on **every** recipient device: `peer.id/username/display_name/avatar_url/verified` equals the other account, never the viewer; `actor_id` and `state` are correct. It repeats the check on the REST responses and on the PostgreSQL `device_outbox` row that backs each WS frame. Baseline run at `release-alpha` @ `4146de4` failed 57 assertions (callee devices received themselves as `peer`); the fixed tree passes 211/211. |
| `verify-message-delivery.mjs` | Two real accounts, one direct chat, two independent real MLS clients (`nexus-crypto-cli` + `stage15-probe`, separate encrypted state files, one process per operation). Creates a real MLS group (commit + Welcome over the real API), sends the commit and applications while B is offline, then recovers via `GET /v1/sync`, a real WS `since_seq=0` replay and paged REST history; proves the DESC history order is not decryptable while the chronological order is; live messages both ways; duplicate idempotency; real NXEK envelope encrypted as an MLS application, decrypted and accepted by the peer (wrong call rejected); unread/read cursor semantics; and an API-process restart + resume pass (unread=1 survives, pending text decrypts, read marker persists). |
| `probe/` (Rust crate) | QA-only probe over the real `nexus-crypto` core: prints epoch/roster, exports the per-call media key, builds the NXEK envelope, and verifies/accepts a received envelope. Used by the message harness; never shipped. |
| `e2e-stage15.ps1` | Orchestrator: static verifiers, Rust (both feature variants), Go `internal/mvp`, Go `internal/poc/delivery`, MLS E2E, stage-15 identity, stage-15 message (+ API restart), browser LiveKit E2E, E2EE matrix, CI evidence. Every row is EXECUTED_PASS / EXECUTED_FAIL / SKIPPED / BLOCKED. |
| `check-stage15-ci.ps1` | Read-only GitHub Actions evidence for the final SHA (adapted from the stage-13 checker): a queued/skipped run, a skipped simulator-test step, or green build without the tests running is **not** a pass. |
| `build-e2ee-matrix.mjs` | Builds the stage → evidence → status → cause-classes table (§18.5) from the executed reports. Missing evidence is SKIPPED, never PASS. |

The message harness needed one real protocol fact that is easy to get wrong:
`messages.client_msg_id` is a PostgreSQL `uuid` column, and the apps send UUIDs
(not ULIDs). The harness uses UUIDs, matching the shipped clients.

### 18.4 Call identity (A): the exact invariant and baseline evidence

For a direct call between account A (devices A1, A2) and account B (devices B1,
B2), every `call.*` event is queued for every device in the chat except the
device that caused it. The identity rule is:

```
viewer device on A  => payload.peer == B (B's id/username/display/avatar/verified)
viewer device on B  => payload.peer == A, and payload.peer.id != B's id  (never self)
```

This must hold for `call.invite`, `call.accept`, `call.reject`, `call.cancel`,
`call.end`, in the REST responses (`POST /v1/chats/{id}/calls`, `GET
/v1/calls/{id}`, `GET /v1/calls/history`, create replay, accept/reject/cancel/end)
and in the persisted `device_outbox` payload that the WS dispatcher sends.

Observed baseline at HEAD `4146de4`: a single shared payload was marshalled for
all recipients (`fanOutCallEvent` -> `fanOutChatEvent` with one byte blob), so
the callee's devices saw themselves as `peer` and the actor's other device saw
the wrong direction on accept/reject/cancel/end. The harness caught it in the WS
phase **and** in the DB phase (57 failed assertions). After the per-recipient
fan-out fix the same harness passes all 211 assertions, including the
`device_outbox` rows. See `.tools/call-harness/logs/stage15/identity/` for the
report of the verified run.

### 18.5 E2EE handshake matrix (B)

The generated matrix is the authoritative record:
`.tools/call-harness/logs/stage15/stage15-e2ee-matrix.json` (and `.md`), built by
`build-e2ee-matrix.mjs`. Legend: **RUNTIME** = executed against the real
API/PostgreSQL/MLS/LiveKit on this host; **STATIC** = executable source verifier
on the product tree; **DEVICE** = requires physical handsets.

| Stage | Evidence | Status | Cause classes distinguished |
|---|---|---|---|
| Call created / invite / accept | RUNTIME: identity harness (REST+WS+DB), browser signalling | EXECUTED_PASS (identity + browser phases) | wrong recipient peer, self-as-callee, missing actor/state, stale outbox payload |
| MLS group / epoch (two independent clients) | RUNTIME: message harness (real Welcome join, epoch agreement), browser keygen evidence | EXECUTED_PASS | welcome missing, epoch mismatch, roster fork, group create failure |
| Key export (both call sides) | RUNTIME: message harness (`peer key == sender key`), browser e2ee phase | EXECUTED_PASS | key export error, roster-digest mismatch, call id not bound |
| NXEK sent | RUNTIME: message harness (`mls_application` ciphertext only) + STATIC `nxek.send_api/send_once` | EXECUTED_PASS | group missing, encrypt failure, send failure, envelope not raw |
| NXEK delivered | RUNTIME: message harness (server relays ciphertext; peer decrypts exact envelope bytes; peer accepts) | EXECUTED_PASS | not delivered, ACK lost, outbox gap, decrypt failure, plaintext leak |
| MLS decrypt (text + media) | RUNTIME: message harness (original text byte-equal), browser (real audio/video E2EE) | EXECUTED_PASS | wrong key, stale epoch, replay rejected, DESC history order, frame-cryptor failure |
| Peer verify / negatives | RUNTIME: message harness (accept OK; wrong call rejected; call-bound key differs) + STATIC `envelope.binding/epochs/early_queue` | EXECUTED_PASS | wrong call, wrong group, stale epoch, removed device, confirmation mismatch |
| SDK E2EE | RUNTIME: browser e2ee phase (real LiveKit insertable-streams frame cryptor, both sides report E2EE, equal-key decrypt, no encryption errors, no key in HTTP) | EXECUTED_PASS | SDK not active, key mismatch, frame-cryptor error, key leak |
| Peer-confirmed gate (SDK-confirmed E2EE **and** verified peer epoch, fail-closed) | STATIC stage-12 verifier `gate.*`, `rotation.*`, `retire.*`, `reconnect.*`; Swift XCTest cases are CI-GATED | STATIC PASS + CI-GATED | SDK unconfirmed, peer epoch mismatch, handshake timeout, early queue expired, rotation failure |
| UI claims E2EE only from the gated state | STATIC `ui.gate_only`; device behaviour CI-GATED | STATIC PASS + CI-GATED | UI claims E2EE before gate, stale gate after rotation |
| Two physical handsets (iPhone + Android) | §18.7 | **BLOCKED** | device audio route, CallKit lock screen, cross-device network, camera/mic permission |

Cause classes are the actual negative branches exercised by the harnesses (wrong
call id, wrong group, stale epoch, duplicate, early envelope, peer confirmation
failure, timeout) and by the static gate verifier. A row is only PASS when its
executed evidence is present; a missing report makes that row SKIPPED and the
matrix exits 2.

### 18.6 Message delivery (C): protocol-level results

| Requirement | How it was executed | Observed evidence |
|---|---|---|
| New MLS group vs existing group | A creates the group and adds B with a real commit+Welcome; subsequent messages are sent without re-adding the peer; the harness asserts exactly **one** `mls_commit` exists | group epoch 1 on both sides; 1 commit; live messages decrypt on both sides |
| Commit + application ordering | B is offline; A sends commit then applications; server returns history **DESC**; the newest item is processed first on a pre-join state snapshot and fails; the chronological order joins via the Welcome and decrypts | failure of the DESC order is recorded as expected; chronological decrypt returns the original bytes |
| Offline | B has no WS while commit/text1/text2/NXEK are sent | B recovers all four via `GET /v1/sync`, WS `since_seq=0` replay, and paged REST history |
| Reconnect | B opens a real `/v1/ws` with `since_seq=0`; events arrive in strictly increasing `seq` and are ACKed | replay + ACK executed |
| Duplicate | same `client_msg_id` re-sent (same and different ciphertext) | HTTP 200 `duplicate`, same `chat_seq`/message id, one DB row, one `message.new` event |
| REST recovery | `GET /v1/chats/{id}/messages?limit=2&before_seq=...` pages until exhausted | every message exactly once, page boundaries strictly older, DESC |
| DESC history ordering | `ORDER BY chat_seq DESC` from the server; app-level decode must reverse | server order asserted; wrong-order decrypt fails, chronological succeeds |
| Recipient decrypts the original text | real MLS encrypt/decrypt of text with Cyrillic, CJK and emoji, exact byte comparison | byte-equal plaintext both REST-recovery and live |
| Unread after open/restart | `GET /v1/chats` unread before/after `POST /read`; API process is **restarted**; resume pass checks unread=1 for the pending text, decrypts it, reads it, and re-checks | unread 4→0→1→0 across the restart; `read_state` persisted |
| Read cursor | `POST /v1/chats/{id}/read` then a smaller stale seq | response/`read_state` stay at the max; `chat.read` reaches the peer; `peer_read_seq` reflects it |
| NXEK / commit not unread | server `unread_count` before reading | `mls_commit` is excluded (bookkeeping); NXEK is an opaque `mls_application`, so **the server counts it** — only the app can filter it (static/CI evidence for the app filter). This is documented, not hidden. |
| No plaintext/key/envelope leak | DB `messages.payload::text`, REST history, API log scan | no plaintext marker, no call key, no envelope hex |

Two API process instances were observed in the restart phase (distinct PIDs,
recorded in `stage15-summary.json`), so the unread/read/MLS-state persistence is
not an artefact of a still-running process.

### 18.7 Two-device iPhone + Android matrix (E) - BLOCKED here, exact procedure

No iPhone, Android phone, Xcode, Android SDK, Apple/Google credentials or VoIP
push provider exists on this host. **Every row in this table is BLOCKED for this
QA pass.** They are not marked PASS and no device behaviour is claimed. The
matrix is the procedure to run on real hardware; the browser harness (real
LiveKit, real E2EE media) and the protocol harnesses above are the executed
evidence that must be complemented, not replaced, by these rows.

Preconditions for the whole matrix:

1. Two accounts in one direct chat (account A and account B). Optionally log a
   second device into each account to verify the "both devices" rule.
2. Signed builds: iOS from the `ios-unsigned-ipa` artifact (re-signed for the
   device) and Android from the `android-apk` artifact; installer must be able
   to reach the API and the LiveKit URL configured on the server
   (`NEXUS_LIVEKIT_URL`).
3. Server API and LiveKit v1.13.9 reachable from the phones; calls configured
   (`NEXUS_LIVEKIT_API_KEY/SECRET/URL`), no APNs/FCM needed for foreground tests.
4. Both phones online, notification/background permissions as shipped; capture
   logs per §18.7.1 and the server-side rows per §18.7.2.

#### 18.7.1 Runner columns

| Runner | How to capture |
|---|---|
| iPhone | Console.app (or `xcrun devicectl ... --console` / `log stream`) filtered by subsystem/process; shared core logs have the `[NEXUS]` prefix; CallKit system logs are under `com.apple.CallKit` |
| Android | `adb logcat -v time` filtered by tags `Bridge`, `Activity`, `Session`, `E2EE`, `Service` and the Skip `[NEXUS] ...` lines |
| Server | on the API host: `docker logs`/journal for the API, LiveKit container logs; read-only SQL used below |

#### 18.7.2 Exact matrix

| # | Scenario | Steps on the two phones | Expected evidence / markers | Status this pass |
|---|---|---|---|---|
| D1 | Caller identity on the callee (no self) | iPhone (account A) opens the direct chat, taps call, chooses audio; Android (account B) answers the incoming screen; repeat with roles swapped | Android incoming UI and CallKit label must show **A's** username/display/avatar/verified and never B itself; iPhone call UI shows B; both devices of each account show the same peer. Server: `device_outbox` row for the `call.invite` of B's device has `payload->'peer'->>'id' = A.id`; B's own id must not appear. iOS/Android logs: `[NEXUS]` call state + WS event `call.invite` with the same `call_id` | **BLOCKED** (no devices) |
| D2 | accept/reject/cancel/end identity on both devices | A calls; B accepts; A ends. Repeat: B rejects; A cancels a ringing call; B ends an active call from the other phone; watch the second device screens | Every event on every device shows the other account as `peer`; actor id matches the phone that acted; no screen shows the callee as itself. Server: `SELECT device_id, payload->'peer'->>'id', payload->>'actor_id', payload->>'state' FROM device_outbox WHERE type LIKE 'call.%' AND chat_id=...` per device | **BLOCKED** |
| D3 | E2EE handshake happy path | Start an audio call, then a video call; keep both apps foreground; on each phone read the in-call E2EE indicator | Both sides reach `active`/E2EE only after the NXEK envelope was received and verified **and** LiveKit reports E2EE active. Logs: `[NEXUS]` group/epoch/key-export; NXEK sent/received markers; `room E2EE active`; media decrypts. UI must not claim E2EE earlier | **BLOCKED** |
| D4 | E2EE gate fails closed | (a) disable network on the callee after signalling but before NXEK delivery; (b) force a stale epoch by adding/removing a device of the account during the ringing phase; (c) kill the app while `connecting` | The call must end/blocks the active phase with an explicit E2EE/handshake error; no plaintext media fallback; key retired; UI never shows E2EE. Logs: handshake timeout/epoch mismatch branches; no key bytes | **BLOCKED** |
| D5 | Epoch rotation after membership change | During a call, add/remove a second device of either account through the normal app flow, then continue talking; then reconnect both phones | The call updates the media E2EE key (LiveKit `updateE2EEKey`) and re-confirms the peer for the new epoch; the old envelope/key is rejected and retired. Logs: rotation/epoch markers | **BLOCKED** |
| D6 | Message delivery in existing group (both directions) | Send text, photo and a file from iPhone, then from Android, in the same chat; lock/unlock and background/foreground one app between sends | Both phones show the original text/media; no re-add of the peer (`DuplicateSignatureKey` must not appear); one MLS commit only. Server: two device rows per chat message | **BLOCKED** |
| D7 | Offline / reconnect / REST recovery | Airplane-mode the Android phone; send several messages from iPhone; disable airplane mode; open the chat; force-quit and relaunch the app | Android recovers every message in chronological order (no "unreadable bubble"), commits processed before the applications that depend on them; unread badge correct | **BLOCKED** |
| D8 | Duplicate + read receipts + unread after restart | Send the same logical message twice from a client that retries (e.g. kill the app between send and ACK), then read on the other phone; force-quit both apps and reopen | Exactly one message after the duplicate; read tick reaches the sender; unread clears on the second device too (same `chat.read`); unread persists correctly across restart; NXEK/commit are never shown as messages or counted as user-visible unread | **BLOCKED** |
| D9 | Incoming call while the app is killed (background/VoIP push) | Kill the app on the callee phone, call it from the other phone | **BLOCKED separately**: iOS CallKit/PushKit wiring exists but requires APNs credentials and a signed device; the Android FCM client for incoming calls is not implemented. A foreground-only call must not be reported as background delivery | **BLOCKED** |
| D10 | CallKit/AVAudioSession, routes, Bluetooth, interruptions, lock screen | Start a call, lock/unlock the iPhone, take/decline a second call, switch speaker/Bluetooth, rotate the Android screen, mute/unmute camera | CallKit UI appears only after media+E2EE; audio route correct; interruption and route changes recover; Android activity lifecycle does not drop the call. Logs: CallKit + `[NEXUS]` audio session markers | **BLOCKED** |
| D11 | Cross-device media quality / camera / mic | 5-minute audio+video call between the two phones; verify remote audio/video both directions, camera flip, mute, network handover Wi-Fi<->LTE | Remote media is real (not a placeholder), E2EE active on both participants, reconnect works. Screenshots/recordings as artefacts | **BLOCKED** |

#### 18.7.3 Server-side checks after a device run

```powershell
# Per-device identity of every call event (the same invariant the stage-15
# call-identity harness asserts automatically):
psql $dsn -At -F '|' -c "SELECT d.user_id, o.device_id, o.type,
  o.payload->'peer'->>'id', o.payload->>'actor_id', o.payload->>'state'
  FROM device_outbox o JOIN devices d ON d.id=o.device_id
  WHERE o.type LIKE 'call.%' AND o.chat_id='<chat id>' ORDER BY o.seq"

# No media/key material stored by the server (metadata only):
psql $dsn -At -c "SELECT type, count(*) FROM messages WHERE chat_id='<chat id>' GROUP BY type"

# Unread / read markers:
psql $dsn -At -c "SELECT user_id, last_read_seq FROM read_state WHERE chat_id='<chat id>'"

# Token/room/log hygiene (read-only diagnostic; works with any captured log):
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\diagnose-mobile-call.ps1 `
  -Dsn $dsn -LogPath <api.log>,<livekit.log> -SkipRoom
```

An implementation-level indicator seen by the call/frame layer (`room E2EE
active`, `[NEXUS] e2ee ...`) is **not** proof that a human could hear/see the
peer. D10/D11 require a human on both devices and a recording/screenshot per
row; until then those rows remain BLOCKED.

### 18.8 Blockers in this pass (exact, not counted as passes)

- **No physical iPhone or Android phone** on this host: D1-D8, D10, D11 in
  §18.7.2 are BLOCKED. No device call, CallKit audio, camera/mic, cross-device
  media or cross-device MLS handshake is claimed.
- **No Xcode/macOS/iOS simulator, no Android SDK/emulator**: the iOS app target
  and the Skip/Kotlin Android build cannot be compiled here. `ios/Tests/**`
  XCTest and the Android instrumented/unit tests are executed by CI
  (`ci.evidence`); a queued/skipped run or a skipped simulator-test step is
  reported as SKIPPED/FAIL, never PASS.
- **No Apple/Google credentials**: APNs/FCM push, TestFlight/Play installs and
  signed-device runs are unavailable; D9 background incoming calls are BLOCKED
  (the Android FCM client for incoming calls is not implemented).
- **No production credentials/captured device token**: production-call and
  device-token diagnostics are not executed; the local harnesses use a local
  API/PostgreSQL and the pinned LiveKit server.
- **Browser E2EE is not device E2EE**: the browser harness uses the real
  livekit-client frame cryptor and real media, but a desktop headless browser is
  not a phone; it is reported as media-plane evidence only.

### 18.9 Executed vs skipped (this pass)

The authoritative machine-readable record is `stage15-summary.json` plus
`stage15-executed-vs-skipped.md` in the git-ignored report directory. The final
table is reproduced here after the verified run:

<!-- STAGE15_RESULTS_START -->
_Results are filled in from `.tools/call-harness/logs/stage15/stage15-summary.json`
of the verified run; every SKIPPED/BLOCKED row carries its exact blocker there._
<!-- STAGE15_RESULTS_END -->

### 18.10 Artifacts

All under the git-ignored `.tools/` tree:

| Path | Content |
|---|---|
| `.tools/call-harness/logs/stage15/stage15-summary.json` | one row per phase, verdict, provenance (branch/SHA/uncommitted paths), Rust/CI results |
| `.tools/call-harness/logs/stage15/stage15-executed-vs-skipped.md` | executed-vs-skipped table with exact blockers |
| `.tools/call-harness/logs/stage15/identity/stage15-call-identity-report.json` | per-device call-identity assertions (REST/WS/DB) |
| `.tools/call-harness/logs/stage15/message/stage15-message-delivery-report.json` | message/ordering/unread/NXEK first pass |
| `.tools/call-harness/logs/stage15/message-restart/stage15-message-restart-report.json` | post-API-restart resume pass |
| `.tools/call-harness/logs/stage15/stage15-e2ee-matrix.json` / `.md` | E2EE handshake matrix + cause classes |
| `.tools/call-harness/logs/stage15/browser/two-client-calls-report.json` | real LiveKit/browser E2EE media evidence (not device proof) |
| `.tools/call-harness/logs/stage15/phase-*.log` | static verifiers, Rust (both variants), Go `internal/mvp`, Go `internal/poc/delivery`, MLS E2E, stage-15 harnesses, browser E2E, CI |
| `.tools/call-harness/logs/stage15/stage15-ci.json` | read-only CI evidence for the final SHA |
