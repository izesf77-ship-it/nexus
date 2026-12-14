# Stage 16.1 QA — Android realtime startup race (independent verification)

**Verdict:** **PASS** for the source-contract and deterministic policy-model regression on the
task-39 fixed working tree; **baseline `d3799b3` reproduces the defect** (verifier exit 1).
This is **not** a physical-device, simulator, or CI claim — see
[What was executed vs not executed](#what-was-executed-vs-not-executed) and
[Physical-device gaps](#physical-device-gaps--not-executed).

- Task: **task-40** (independent QA). Fix under test: **task-39** (`lifecycle`), uncommitted
  working-tree changes to `Sources/NexusAndroid/Session.swift`,
  `Sources/NexusAndroid/NexusAndroidApp.swift`, `Sources/NexusAndroid/AndroidCallCenter.swift`.
- Baseline: `release-alpha` @ `d3799b35a3fd56ac5635a4b21faeb88233476214` (clean extraction, not the
  working tree).
- Host: Windows; Node.js v24.19.0. No macOS/Xcode/Swift toolchain and no Android
  device/emulator were used in this QA pass.
- QA wrote only: `scripts/android/verify-lifecycle.mjs` (new),
  `ios/Tests/RealtimeAckContractTests.swift` (5 new tests + driver/helpers),
  `docs/calls/STAGE16_1_QA.md` (new). **No production edits by QA.**

## Result summary

| | baseline `d3799b3` | fixed working tree (task-39) |
|---|---|---|
| `node scripts/android/verify-lifecycle.mjs [--repo <baseline>]` | **exit 1**, 3 passed / 13 failed | **exit 0**, 16 passed / 0 failed |
| Race reproduced by the regression test | **yes** (S1, S1b, S2, S3, S4, S5, S6, L1, L2, L3, L4, L6 fail) | no (all pass) |
| New Swift tests (`RealtimeAckContractTests.swift`) | not present in `d3799b3` (T1 fails) | present; tree-sitter syntax parse `OK` |
| Swift XCTest execution | not run here (no Xcode/Swift) | not run here; iOS CI remains the runtime gate |

The regression test fails on `d3799b3` because of **production behavior**, not only because the new
tests are absent: baseline fails S1/S2/S3/S4/S5/S6 and the race scenarios. L1 shows the four
immediate events (`message.new`, `mls_commit`, NXEK, `call.invite`) all ACKed and **lost** with
`lastSeq=4`; L2 shows an event ACKed while the session is transitional and never redelivered.

Confirmed independently: overlaying the new `RealtimeAckContractTests.swift` on a copy of the
clean baseline (so T1 passes) still yields **4 passed / 12 failed, exit 1** — T1, R1, R2 and L5 pass;
S1, S1b, S2, S3, S4, S5, S6, L1, L2, L3, L4 and L6 fail on production behavior. Reproduce with
`--repo <baseline copy with ios/Tests/RealtimeAckContractTests.swift overlaid>`.

## Defect mechanics confirmed on baseline

1. `Session.establish` awaited `AndroidCallAppWiring.sessionDidSignIn(self)`.
2. Baseline `sessionDidSignIn` attached the call flow, bound `AndroidCallCenter`, and then called
   `startRealtime(api:)` **while `session.phase` was still `.launching`** (first login) or
   `.signedOut` (re-login). Only afterwards did `establish` set `phase = .signedIn`.
3. `RealtimeClient` connected and the server immediately replayed the device outbox backlog
   (events are sent before the `ready` frame; see `internal/poc/delivery/ws.go`).
4. Baseline `applyRealtime` began with `guard let appSession, appSession.phase == .signedIn else
   { return .drop }`. `.drop` is defined as "intentionally not applicable — ACK it so it does not
   block the stream". `RealtimeClient.applyEvent` therefore called `registerSuccess`,
   `lastSeq = max(lastSeq, seq)` and `sendAck` for events that had **not been applied**.
5. The server received the ACK and retired the outbox row. The first events after login / around a
   fast logout→login were lost permanently. Baseline verifier L1: 4/4 events ACKed, 0 applied,
   `lastSeq=4`.

The shared `RealtimeClient` itself already implements the correct ACK contract: check R1 passes on
**both** baseline and fixed, and L5 (reconnect) passes on baseline too. The bug was the Android
application layer classifying "not ready yet" as `.drop` (an intentional refusal) instead of
`.retry`, combined with starting the socket before `phase = .signedIn`.

## Required fix verified (task-39)

- **Order:** `sessionDidSignIn` = drain teardown → guard MLS bridge → attach → guard attached →
  stop stale realtime → bind; **no WS start**. `establish` then commits
  `phase = .signedIn` under the epoch guard and calls the new
  `AndroidCallAppWiring.sessionDidBecomeReady(self)`. Only that function starts the WS, and only if
  `session.phase == .signedIn`, `NXCallService.shared.isAttached`, and
  `AndroidCallCenter.shared.isBound(to: session)`; a `false` result rolls the half-signed-in
  session back and throws `superseded`.
- **Classification in `applyRealtime`:** no bound session → `.drop`; `.signedOut` → `.drop`;
  `.launching` → `.retry` (`session_transitional`); `.signedIn` but not ready →
  `.retry` (`call_service_not_ready`); stale generation → `.retry`
  (`stale_realtime_generation`). `recoverRealtimeEvent` has the same generation/phase/ready gate
  and returns `false`, so `RealtimeClient` reconnects without ACK when recovery is not safe.
  Torn-down closures (`self == nil`) return `.retry`, never `.drop`.
- **Sign-out:** `Session.signOut` is `@MainActor`; `sessionDidSignOut` is synchronous on the main
  actor and stops WS + unbinds **before** registering the async detach task. Detach remains
  serialized with the next login through `AndroidCallTeardown.drain()` (called in both `establish`
  and `sessionDidSignIn`).
- **Single client / generations:** one `RealtimeClient(` construction and one `startRealtime(` call
  site; `startRealtime` requires `isRealtimeReady` and returns `true` if a client already exists;
  `stopRealtime` bumps `realtimeGeneration` first, clears `realtime`, then stops the client; each
  client's apply/recover closures capture their generation and return `.retry` when the centre is
  gone. `bind(to:)` tears down a different bound session first.
- **Call gating:** `canStartCalls = isCallServiceReady && bound && appSession?.phase == .signedIn &&
  !isPresenting && !isWorking`; ChatView (audio + video) and ProfileView (call back) already
  disable the buttons on it.
- **Logout/login race:** auth epoch invalidates stale attempts, is checked after the awaited wiring
  and inside the phase commit, and stale generations cannot apply to a new login.

## QA artifacts

| File | Role |
|---|---|
| `scripts/android/verify-lifecycle.mjs` | New, self-contained offline Node ESM verifier. `--repo <dir>` (default repo root), `--verbose`, `--json`. Exit 0 only when every check passes. Layer 1 = source-contract checks over the real Swift files; layer 2 = deterministic policy model driven by the parsed source facts. |
| `ios/Tests/RealtimeAckContractTests.swift` | 5 new regression tests plus a small `RealtimeAckContractDriver` and real in-memory MLS helpers. Existing 7 tracker tests are unchanged. |
| `docs/calls/STAGE16_1_QA.md` | This report. |

No production source was modified by QA. The production diff in the fixed tree
(`Sources/NexusAndroid/{Session,NexusAndroidApp,AndroidCallCenter}.swift`) belongs to task-39.

### New Swift tests (`NexusTests`, run by iOS CI)

1. `testRetryResultNeverAcknowledgesOrAdvancesLastSeq` — `.retry` never ACKs, never moves the
   watermark, and is not treated as a duplicate; redeliveries re-run apply.
2. `testRetryThenSuccessfulApplyAcknowledgesExactlyOnce` — after a retry, the successful apply ACKs
   once and advances `lastSeq` once; following events continue from it.
3. `testDuplicateReplayAfterAckIsNotReapplied` — a replay at/below `lastSeq` is re-ACKed without
   invoking apply (covers lost ACKs / outbox replay).
4. `testRetryBudgetIsBoundedAndEventuallyAcknowledges` — failures below `maxAttempts` are never
   ACKed; the budget-exhausting failure is dropped+ACKed so one poison event cannot stall the
   stream; a later event is independent.
5. `testMLSApplicationKeyNotConsumedOnRetryAndNeverUsedTwice` — with two real in-memory MLS devices,
   an application that cannot decrypt yet (welcome not applied) yields `.retry` with no ACK; after
   recovery the **same** event decrypts and is ACKed once; a duplicate replay is re-ACKed without
   touching the now-consumed one-shot key (control: a second decryption of the same ciphertext
   fails and is reported unresolved).

Seam note: `RealtimeClient` owns its `URLSessionWebSocketTask` and its apply/ACK loop privately and
has no injectable transport; production was **not** modified to add one. These tests exercise the
shared, existing seam — `RealtimeAckTracker` + `RealtimeApplyResult` (plus
`CryptoBridge.inMemoryForTests` / `MLSChat.decodeWithReport` for the MLS part). The driver mirrors
`RealtimeClient.applyEvent`'s decision table, and verifier check **R1** statically asserts that
`RealtimeClient.applyEvent` still implements exactly those rules. The socket loop itself is still
covered only by the iOS CI run and physical-device/manual checks.

## Verifier checks

| ID | What it verifies | baseline | fixed |
|---|---|---|---|
| S1 | `establish`: auth → awaited `sessionDidSignIn` (attach before bind, drain, no WS) → `phase = .signedIn` → WS start only after; ready function exists and starts WS | FAIL | PASS |
| S1b | `sessionDidBecomeReady` guards signed-in + attached + bound session, returns Bool, rolls back + throws if not ready | FAIL | PASS |
| S2 | `applyRealtime`: no session / `.signedOut` → `.drop`; `.launching` / not-ready / stale generation → `.retry`; recover gated; nil-self → `.retry` | FAIL | PASS |
| S3 | `signOut` `@MainActor`; WS stop synchronous via `sessionDidSignOut` and before detach; synchronous unbind; teardown registered outside the Task; epoch invalidated | FAIL | PASS |
| S4 | One `RealtimeClient` construction / one `startRealtime` call site; idempotent + ready-gated start; generation bumped on start/stop and captured; stop clears transport; nil-self closures → `.retry`/`false`; stale-session bind guard | FAIL | PASS |
| S5 | `canStartCalls` requires attached + bound + signedIn; `isCallServiceReady = service.isAttached`; ChatView (2) + ProfileView (1) buttons gated on it | FAIL | PASS |
| S6 | Drain before attach in both `establish` and `sessionDidSignIn`; `requireCurrentAttempt` after wiring; phase commit checks epoch; signOut invalidates epoch; synchronous stop + teardown registration; ready failure rollback; signedOut/no-session drop covered | FAIL | PASS |
| R1 | `RealtimeClient`: `.retry` never ACKs / advances `lastSeq` (until bounded `dropAfterRecovery`), recovery then reapply without ACK; `.applied` ACKs once after apply; `.drop` ACKs once; duplicate re-ACKs without apply/watermark move; `ready` frame does not advance; reconnect uses `sinceSeq: lastSeq`; `stop()` cancels transport; `start()` single-client; apply loop aborts on stop | PASS | PASS |
| R2 | Android immediate events: `call.*` handled; `mls_commit`/`mls_application` routed, unresolved/unknown chat → `.retry` (not drop); `ingestLiveMessage` requires signedIn, dedupes handled envelope IDs before `decodeWithReport` and returns `.applied`; handled IDs persist across restart; NXEK classified before chat and never in history | PASS | PASS |
| T1 | The 5 new Swift tests and the existing seams (`RealtimeAckTracker`, `CryptoBridge.inMemoryForTests` + `decodeWithReport`, driver) are present in `ios/Tests/RealtimeAckContractTests.swift` | FAIL (tests absent) | PASS |
| L1 | Immediate `message.new` (application), `mls_commit`, NXEK, `call.invite` at WS connect/login: applied 4/4, ACKed once each, lost 0, `lastSeq=4` | FAIL (0 applied, 4 ACKs, 4 lost) | PASS |
| L2 | Event in transitional state → `.retry`, no ACK, `lastSeq` unchanged; redelivery after signedIn applies, ACKs once, key used once | FAIL | PASS |
| L3 | Logout during connect: synchronous stop → dying session never ACKs; event remains pending for next login and then applies | FAIL (ACKed while logging out, lost) | PASS |
| L4 | Fast logout/login: drain + epoch + sync stop + single client facts; first event after relogin applied once, one active client, no cross-stop | FAIL (event lost) | PASS |
| L5 | Reconnect: resumes from ACKed `lastSeq`; transient failure retried without ACK, then applied/ACKed once; lost-ACK replay re-ACKed without reapply; poison event bounded after 4 attempts; MLS key used once; lost 0 | PASS | PASS |
| L6 | App restart: handled IDs restored; unacked events replayed from server with `sinceSeq=0`; already-handled message deduped (no second MLS key use), new message applied; lost 0 | FAIL (2 lost, 0 keys used) | PASS |

L* are **logical scenarios** executed by a deterministic policy model in the script, not the app:
the model's inputs are the facts parsed in layer 1 (WS order, `.drop`/`.retry` classification, ACK
rules, dedupe). For example L1 uses the parsed `establish` order and `applyRealtime` transitional
policy and produces "0 applied / 4 ACKs / 4 lost" on baseline and "4 applied / 4 ACKs / 0 lost" on
the fixed tree.

## Commands

### Baseline extraction and failing regression run (executed)

```powershell
cd C:\Users\admin\Desktop\nexusgram
$base = Join-Path $env:TEMP 'nexusgram-baseline-d3799b3'
git archive --format=zip d3799b3 Sources/NexusAndroid ios/Nexus/Core ios/Nexus/CallsCore ios/Tests docs/calls -o "$base.zip"
Expand-Archive -Path "$base.zip" -DestinationPath $base -Force
node scripts/android/verify-lifecycle.mjs --repo $base   # exit 1
```

(`d3799b3` has no `scripts/android`; the new script is run from the fixed working tree against the
clean baseline extraction of its sources and tests.)

### Fixed tree pass (executed)

```powershell
cd C:\Users\admin\Desktop\nexusgram
node scripts/android/verify-lifecycle.mjs            # exit 0, 16/16
node scripts/android/verify-lifecycle.mjs --verbose  # with per-check evidence
```

### Swift syntax check (executed; syntax only)

```powershell
cd C:\Users\admin\Desktop\nexusgram\.tools\iosregress
node parse-check.js ..\..\ios\Tests\RealtimeAckContractTests.swift
# OK      RealtimeAckContractTests.swift
node parse-check.js ..\..\Sources\NexusAndroid\AndroidCallCenter.swift
# OK      AndroidCallCenter.swift
```

`Session.swift` and `NexusAndroidApp.swift` still show the **same** tree-sitter grammar errors as
`d3799b3` (13 and 20 respectively, e.g. the pre-existing lazy-direct-chat code and `/* SKIP @bridge */`
declarations); the fix introduced no new parse errors. This is a syntax check, not a type check.

### Not executed here (requires macOS / CI / devices)

- `xcodebuild build-for-testing` / `xcodebuild test-without-building` for the `Nexus` scheme
  (`NexusTests`, sources `ios/Tests` — `.github/workflows/ios-unsigned-ipa.yml`).
- Android build/install and any device/emulator or real WebSocket run.
- End-to-end server + outbox ACK verification with two accounts/devices.

The fixed tree is uncommitted; CI evidence must be collected after the lead commits/pushes.

## Baseline output (actual, baseline `d3799b3`, exit 1)

Command: `node scripts/android/verify-lifecycle.mjs --repo <clean d3799b3 extraction>`

```text
[FAIL] S1 establish order: auth -> attach/bind -> phase=.signedIn -> WS start only after (no WS in sessionDidSignIn)
       sessionDidSignIn call awaited=true, before phase=true, ready call after phase=false (none)
       WS starts before phase=true, from sessionDidSignIn=true
       sessionDidSignIn: attach-before-bind=true, drain=true, bridge-guard=true, attached-guard=true, startsRealtime=true
       ready function: found=false, startsRealtime=false, phase-guard=false, attached-guard=false, bound-session-guard=false, returnsBool=false, failure rollback+throw=false
[FAIL] S1b sessionDidBecomeReady starts the single WS only for the signed-in, attached, bound session; fallback rejects and rolls back
       ready fn=none; guards phase/attached/bound=false/false/false; ready failure -> rollback+throw=false
[FAIL] S2 applyRealtime: transitional session -> .retry (not .drop); .signedOut/no session -> .drop; stale generation -> .retry
       no-session -> .drop=true; .signedOut -> .drop=false; transitional (.launching) -> retry=false / drop=true; readiness -> .retry=false; generation -> .retry=false
       recoverRealtimeEvent gated (phase+ready+generation)=false; torn-down self in apply closure -> .retry=false
       guards before dispatch: guard(let appSession, appSession.phase == .signedIn) -> drop
[FAIL] S3 signOut stops WS synchronously and before detach; unbind clears session; teardown registered synchronously
       signOut @MainActor=false; sync WS stop=false; sync unbind=false; stop before detach=false; detach found=true
       teardown registered outside Task=true; epoch invalidated=true
       WS stop for sessionDidSignOut only exists inside a deferred Task (not synchronous)
       signOut @MainActor=false; sync stop via=none; sync unbind=false; detach found=true; register sync=true; stop-before-detach=false
[FAIL] S4 single realtime client: idempotent start, one RealtimeClient site, generation/callbacks cleared by stop, nil-self -> .retry
       one RealtimeClient construction=true, one startRealtime call site=true; start idempotent=true, requires ready=false; start count=false, generation bumped start/stop=false/false, captured=false
       stopRealtime nils client & stops transport=true, sync=true; unbind stops realtime=true, clears session=true; bind stale-session guard=false
       apply closure nil-self -> .retry=false, recover nil-self -> false=true
       one RealtimeClient=true; startRealtime call sites=1; idempotent=true; generation stop/start=false/false; oneStart=false
[FAIL] S5 call buttons gated by signedIn + attached + bound (canStartCalls) and used by ChatView/ProfileView
       canStartCalls: attached=true, signedIn=false, bound=false; isCallServiceReady=service.isAttached=true
       UI call buttons gated: ChatView=2, ProfileView=1
       canStartCalls = isCallServiceReady && !isPresenting && !isWorking
[FAIL] S6 logout/login race: teardown drain before attach, auth epoch after every await + phase commit, sync signOut state
       establish drain=true; sessionDidSignIn drain=true; requireCurrentAttempt after wiring=true; phase commit checks epoch=true
       signOut invalidates epoch=true; registers teardown outside Task=true; sync stop=false; ready failure rollback+throw=false
       signedOut/no-session -> .drop covered=false
[PASS] R1 shared RealtimeClient ACK contract: retry never ACKs/advances lastSeq; applied ACKs once after apply; duplicate replay safe; ready frame does not advance; reconnect resumes from lastSeq
[PASS] R2 Android immediate-event routing: call.* handled, mls_commit/mls_application/NXEK routed (retry not ACK) with one-shot MLS dedupe
[FAIL] T1 ios/Tests/RealtimeAckContractTests.swift contains the new ACK/retry/replay/MLS-key regression tests using existing seams
       tests present: testRetryResultNeverAcknowledgesOrAdvancesLastSeq=false, testRetryThenSuccessfulApplyAcknowledgesExactlyOnce=false, testDuplicateReplayAfterAckIsNotReapplied=false, testMLSApplicationKeyNotConsumedOnRetryAndNeverUsedTwice=false, testRetryBudgetIsBoundedAndEventuallyAcknowledges=false
[FAIL] L1 logical: immediate message.new/mls_commit/NXEK/call.invite at WS connect/login are applied, ACKed once, never lost
       tree order: WS started after signedIn=false (baseline: startRealtime inside sessionDidSignIn)
       immediate events (waiting at connect): applied=0/4, ACKs=4, lastSeq=4, lost=4 ["m1","c1","nxek1","call1"]
       applyRealtime treats the transitional state as drop -> ACKed and lost before signedIn
[FAIL] L2 logical: event in transitional state -> .retry, no ACK/lastSeq, safe redelivery after signedIn, key used once
       transitional apply => dropped; ACK=1, lastSeq=1, applied=0, keyUses=0
       server did not redeliver: event was already ACKed while transitional -> lost
[FAIL] L3 logical: logout during connect stops WS synchronously, dying session never ACKs, next login receives event
       signOut sync WS stop=false (deferred Task; WS can still ACK events after logout); event while logging out => dropped, ACK=1, lastSeq=1
       server pending for next login=0; next login redelivery => none; applied=0, ACKs=1
[FAIL] L4 logical: fast logout/login drains teardown, epoch prevents stale sign-in, single client, no cross-stop, first event applied
       drain/epoch/sync-stop/single-client facts: false; immediate relogin event => applied=0, ACKs=1, lost=1, activeClients=1, clientsCreated=2
[PASS] L5 logical: reconnect after network loss resumes from lastSeq; retries never ACK prematurely; duplicate replay safe; bounded poison budget; key used once
[FAIL] L6 logical: app restart replays unacked events; handled-ID dedupe prevents double MLS key use; no event lost
       WS after signedIn=false; handled IDs survive restart=true; replay after restart: applied=0/2, ACKs=2, lost=2
       MLS key uses before restart m1=0, m2=0; after replay m1=0, m2=0, m3=0 (must be 0/0/1)

summary: 3 passed, 13 failed, 16 total
RESULT: FAIL
```

## Fixed output (actual, task-39 working tree, exit 0)

Command: `node scripts/android/verify-lifecycle.mjs` (non-verbose)

```text
[PASS] S1 establish order: auth -> attach/bind -> phase=.signedIn -> WS start only after (no WS in sessionDidSignIn)
[PASS] S1b sessionDidBecomeReady starts the single WS only for the signed-in, attached, bound session; fallback rejects and rolls back
[PASS] S2 applyRealtime: transitional session -> .retry (not .drop); .signedOut/no session -> .drop; stale generation -> .retry
[PASS] S3 signOut stops WS synchronously and before detach; unbind clears session; teardown registered synchronously
[PASS] S4 single realtime client: idempotent start, one RealtimeClient site, generation/callbacks cleared by stop, nil-self -> .retry
[PASS] S5 call buttons gated by signedIn + attached + bound (canStartCalls) and used by ChatView/ProfileView
[PASS] S6 logout/login race: teardown drain before attach, auth epoch after every await + phase commit, sync signOut state
[PASS] R1 shared RealtimeClient ACK contract: retry never ACKs/advances lastSeq; applied ACKs once after apply; duplicate replay safe; ready frame does not advance; reconnect resumes from lastSeq
[PASS] R2 Android immediate-event routing: call.* handled, mls_commit/mls_application/NXEK routed (retry not ACK) with one-shot MLS dedupe
[PASS] T1 ios/Tests/RealtimeAckContractTests.swift contains the new ACK/retry/replay/MLS-key regression tests using existing seams
[PASS] L1 logical: immediate message.new/mls_commit/NXEK/call.invite at WS connect/login are applied, ACKed once, never lost
[PASS] L2 logical: event in transitional state -> .retry, no ACK/lastSeq, safe redelivery after signedIn, key used once
[PASS] L3 logical: logout during connect stops WS synchronously, dying session never ACKs, next login receives event
[PASS] L4 logical: fast logout/login drains teardown, epoch prevents stale sign-in, single client, no cross-stop, first event applied
[PASS] L5 logical: reconnect after network loss resumes from lastSeq; retries never ACK prematurely; duplicate replay safe; bounded poison budget; key used once
[PASS] L6 logical: app restart replays unacked events; handled-ID dedupe prevents double MLS key use; no event lost

summary: 16 passed, 0 failed, 16 total
RESULT: PASS
```

Full output of `node scripts/android/verify-lifecycle.mjs --verbose` (actual, task-39 working tree;
header lines omitted):

```text
[PASS] S1 establish order: auth -> attach/bind -> phase=.signedIn -> WS start only after (no WS in sessionDidSignIn)
       sessionDidSignIn call awaited=true, before phase=true, ready call after phase=true (sessionDidBecomeReady)
       WS starts before phase=false, from sessionDidSignIn=false
       sessionDidSignIn: attach-before-bind=true, drain=true, bridge-guard=true, attached-guard=true, startsRealtime=false
       ready function: found=true, startsRealtime=true, phase-guard=true, attached-guard=true, bound-session-guard=true, returnsBool=true, failure rollback+throw=true
[PASS] S1b sessionDidBecomeReady starts the single WS only for the signed-in, attached, bound session; fallback rejects and rolls back
       ready fn=sessionDidBecomeReady; guards phase/attached/bound=true/true/true; ready failure -> rollback+throw=true
[PASS] S2 applyRealtime: transitional session -> .retry (not .drop); .signedOut/no session -> .drop; stale generation -> .retry
       no-session -> .drop=true; .signedOut -> .drop=true; transitional (.launching) -> retry=true / drop=false; readiness -> .retry=true; generation -> .retry=true
       recoverRealtimeEvent gated (phase+ready+generation)=true; torn-down self in apply closure -> .retry=true
       guards before dispatch: guard(let appSession) -> drop | guard(isRealtimeReady) -> retry | guard(generation == realtimeGeneration) -> retry
[PASS] S3 signOut stops WS synchronously and before detach; unbind clears session; teardown registered synchronously
       signOut @MainActor=true; sync WS stop=true via sessionDidSignOut; sync unbind=true; stop before detach=true; detach found=true
       teardown registered outside Task=true; epoch invalidated=true
       signOut @MainActor=true; sync stop via=sessionDidSignOut; sync unbind=true; detach found=true; register sync=true; stop-before-detach=true
[PASS] S4 single realtime client: idempotent start, one RealtimeClient site, generation/callbacks cleared by stop, nil-self -> .retry
       one RealtimeClient construction=true, one startRealtime call site=true; start idempotent=true, requires ready=true; start count=true, generation bumped start/stop=true/true, captured=true
       stopRealtime nils client & stops transport=true, sync=true; unbind stops realtime=true, clears session=true; bind stale-session guard=true
       apply closure nil-self -> .retry=true, recover nil-self -> false=true
       one RealtimeClient=true; startRealtime call sites=1; idempotent=true; generation stop/start=true/true; oneStart=true
[PASS] S5 call buttons gated by signedIn + attached + bound (canStartCalls) and used by ChatView/ProfileView
       canStartCalls: attached=true, signedIn=true, bound=true; isCallServiceReady=service.isAttached=true
       UI call buttons gated: ChatView=2, ProfileView=1
       canStartCalls = isCallServiceReady && bound && appSession?.phase == .signedIn && !isPresenting && !isWorking
[PASS] S6 logout/login race: teardown drain before attach, auth epoch after every await + phase commit, sync signOut state
       establish drain=true; sessionDidSignIn drain=true; requireCurrentAttempt after wiring=true; phase commit checks epoch=true
       signOut invalidates epoch=true; registers teardown outside Task=true; sync stop=true; ready failure rollback+throw=true
       signedOut/no-session -> .drop covered=true
[PASS] R1 shared RealtimeClient ACK contract: retry never ACKs/advances lastSeq; applied ACKs once after apply; duplicate replay safe; ready frame does not advance; reconnect resumes from lastSeq
       retry: no ACK=true, no lastSeq advance=true, recovery+reapply(no ACK)=true; bounded drop after 4 attempts=true
       applied: ACK once=true, ACK after apply/lastSeq=true; drop: ACK once=true; duplicate: re-ACK without apply/lastSeq=true
       ready frame no advance=true; reconnect sinceSeq=lastSeq=true; stop cancels transport=true; start idempotent=true; loop aborts on stop=true
       retry: ack=0 lastSeqMove=false; applied: ack=1; drop: ack=1; duplicateSafe=true
[PASS] R2 Android immediate-event routing: call.* handled, mls_commit/mls_application/NXEK routed (retry not ACK) with one-shot MLS dedupe
       ingestLiveMessage: signedIn guard=true, handled-ID dedupe before decode=true, dedupe -> .applied=true, unresolved -> .retry=true; handled IDs persist across restart=true
       call.* -> handleRealtimeEvent=true; MLS payload/route -> .retry on unresolved=true; NXEK classified before chat & never in history=true/true; handler seam=true
[PASS] T1 ios/Tests/RealtimeAckContractTests.swift contains the new ACK/retry/replay/MLS-key regression tests using existing seams
       tests present: testRetryResultNeverAcknowledgesOrAdvancesLastSeq=true, testRetryThenSuccessfulApplyAcknowledgesExactlyOnce=true, testDuplicateReplayAfterAckIsNotReapplied=true, testMLSApplicationKeyNotConsumedOnRetryAndNeverUsedTwice=true, testRetryBudgetIsBoundedAndEventuallyAcknowledges=true
[PASS] L1 logical: immediate message.new/mls_commit/NXEK/call.invite at WS connect/login are applied, ACKed once, never lost
       tree order: WS started after signedIn=true; immediate events applied=4/4, ACKs=4, lost=0, lastSeq=4
[PASS] L2 logical: event in transitional state -> .retry, no ACK/lastSeq, safe redelivery after signedIn, key used once
       transitional apply => retry-no-ack; ACK=0, lastSeq=0, applied=0, keyUses=0
       server redelivery after signedIn => applied; ACKs=1, lastSeq=1, keyUses=1
[PASS] L3 logical: logout during connect stops WS synchronously, dying session never ACKs, next login receives event
       signOut sync WS stop=true; event while logging out => not-delivered, ACK=0, lastSeq=0
       server pending for next login=1; next login redelivery => applied; applied=1, ACKs=1
[PASS] L4 logical: fast logout/login drains teardown, epoch prevents stale sign-in, single client, no cross-stop, first event applied
       drain/epoch/sync-stop/single-client facts: true; immediate relogin event => applied=1, ACKs=1, lost=0, activeClients=1, clientsCreated=2
[PASS] L5 logical: reconnect after network loss resumes from lastSeq; retries never ACK prematurely; duplicate replay safe; bounded poison budget; key used once
       initial ACKed lastSeq=2; retry loop: attempts=2, outcome=applied, ACKs(seq3) before replay=1, lastSeq=3, noAckOnRetry=true
       replay after lost ACK => duplicate-acked (ACKs for seq3 now=2, re-ACK only); MLS key uses for m3=1; poison event: attempts=4, ACKs=1; lost=0
[PASS] L6 logical: app restart replays unacked events; handled-ID dedupe prevents double MLS key use; no event lost
       WS after signedIn=true; handled IDs survive restart=true; replay after restart: applied=2/2, ACKs=2, lost=0
       MLS key uses before restart m1=1, m2=1; after replay m1=0, m2=0, m3=1 (must be 0/0/1)

summary: 16 passed, 0 failed, 16 total
RESULT: PASS
```

## Logical scenario coverage

| Requested scenario | Verifier case | Mechanism checked |
|---|---|---|
| Immediate `message.new` / `mls_commit` / NXEK / `call.invite` after WS connect/login | L1 (+ R2) | WS is started only after `phase = .signedIn`; all four event types are applied before being ACKed; 4/4 ACKs and no loss |
| No ACK before apply; no premature `lastSeq`; safe redelivery | L2, L5, R1 | `.retry` never sends ACK / moves `lastSeq`; recovery then reapply; apply only after handler returns |
| Event in transitional state → retry, not drop | L2, S2 | `.launching` / not-ready / stale generation → `.retry`; no-session / signed-out → `.drop` |
| Logout during connect | L3, S3 | WS stop + unbind are synchronous in `signOut` before the detach task; in-flight old callbacks are generation-invalidated and return `.retry`; dying session never ACKs; next login receives the pending event |
| Fast logout → login | L4, S4, S6 | Teardown registered synchronously and drained before attach; epoch guard rejects stale attempts; one realtime client via idempotent start; no cross-stop |
| Reconnect after network loss | L5, R1 | reconnect uses `sinceSeq: lastSeq`; retry budget persists per seq; duplicate replay re-ACKs without applying; bounded drop after 4 attempts |
| App restart | L6 (+ R2) | new client starts from `sinceSeq=0`; server replays only unacked events; handled IDs restored from the Android history cache; dedupe returns `.applied` without a second MLS key use |
| No double MLS key use | L2, L5, L6 + Swift test 5 | duplicate/already-handled events never reach decrypt again; a failed-before-decrypt attempt does not consume the one-shot key |

Layer 2 is a model: `scripts/android/verify-lifecycle.mjs` does not execute Swift or open a socket.
Its policy inputs are read from the fixed Swift source, so the model flips between FAIL and PASS with
the source contract (as demonstrated by the two captured runs).

## What was executed vs not executed

| Item | Status | Evidence |
|---|---|---|
| Baseline d3799b3 regression run | **EXECUTED — FAIL** (expected) | baseline output above; exit 1 |
| Fixed tree verifier | **EXECUTED — PASS** | fixed output above; exit 0, 16/16 |
| Swift test syntax parse (tree-sitter) | **EXECUTED — OK** for `RealtimeAckContractTests.swift` | `parse-check.js`; syntax only |
| Swift XCTest (`NexusTests`) | **NOT EXECUTED here** — no macOS/Xcode/Swift on this host | must run in iOS CI after commit/push; this report makes no pass claim for the XCTest bundle |
| Android build / install / launch | **NOT EXECUTED here** | no device/emulator; APK/CI run must be done by lead |
| Real WebSocket / server outbox / two-device runtime | **NOT EXECUTED here** | covered only by the deterministic model and existing server/client unit tests |
| Physical-device manual matrix (below) | **BLOCKED** | requires two physical devices and a running server |

## Physical-device gaps — NOT EXECUTED

No physical Android or iOS device was used, and no device pass is claimed. The following checks
still require real hardware/CI:

1. **Android + server, immediate events:** install the fixed APK (and a baseline APK for contrast),
   log in two accounts, and have the peer send a message / create a group commit / start a call /
   send an NXEK call key immediately after login and immediately after WS connect. On the receiver,
   verify the first events are applied and no `WS_EVENT_DROPPED` (`not_applicable` /
   `retry_budget_exhausted`) is recorded for them. On baseline, the first events in the window are
   expected to be ACKed and lost; on the fixed build, no `WS_EVENT_RETRY` with reason
   `session_transitional` / `call_service_not_ready` should be needed on a normal login, and
   `WS_DISCONNECTED` skipped records should not appear (`session_not_signed_in`,
   `call_service_not_attached`, `session_not_bound`, `session_not_ready`).
2. **Logout during connect:** tap sign-out while the WS is still connecting; confirm no event is
   applied/ACKed after `SESSION_SIGNED_OUT` and the next login receives the pending event.
3. **Fast logout → login:** confirm one WS client is created per login (`realtimeStartCount` and
   diagnostics), no old teardown stops the new transport, and old-generation callbacks are rejected
   with `stale_realtime_generation` if they appear at all.
4. **Reconnect after network loss:** toggle airplane mode / drop Wi-Fi; events sent during the loss
   must arrive after reconnect (from `sinceSeq=lastSeq`), with retry attempts never ACKing early and
   no duplicate message/key use (`messageDuplicateIgnored` is acceptable).
5. **App restart:** kill the process, relaunch, log in, and verify unacked outbox events are
   redelivered and applied, already-handled messages are deduped (no `crypto_failed`/empty bubble),
   and the chat history matches the server.
6. **NXEK/call handshake:** start a call immediately after login; verify the NXEK key envelope reaches
   the call layer and the handshake completes (not "sent=1, received=0"). This is real-media
   dependent and was not exercised here.
7. **iOS:** the new `RealtimeAckContractTests` and the existing `NexusTests` bundle must run under
   Xcode/CI; no simulator or device run happened in this QA pass.

For all of the above, collect the in-app diagnostics / device logs (the debug console from the
diagnostics work surfaces `WS_*`, `SESSION_*`, `CALL_SERVICE_*` events) and attach them to the
stage evidence; this report intentionally does not claim them.

## Independent review notes / residual risks

- **`.signedOut → .drop` nuance:** during a re-login the `Session` object's phase remains `.signedOut`
  until the post-attach commit sets `.signedIn`. `applyRealtime` would classify a callback in that
  window as `.drop`. This is safe with the implemented ordering because (a) the WS is not started
  until `sessionDidBecomeReady` after `.signedIn`, (b) the previous transport is stopped
  synchronously and its generation invalidated in `signOut`/`sessionDidSignIn`, and (c) a stopped
  client cannot deliver an ACK on its cancelled socket. The `.launching`, signed-in-without-ready and
  stale-generation paths all return `.retry`. If the WS start order ever changes again (or a distinct
  signing-in phase is introduced), this classification should be revisited — S1/S2/S6 would catch
  the order regression.
- **RealtimeClient / retry semantics:** R1 passes on baseline and fixed; the shared client's
  `.drop` ACK behavior is intentional and `.retry` is never ACKed. The regression guard is the
  Android classification + ordering, not a change to `RealtimeClient`.
- **Socket loop coverage:** the new Swift tests drive the shared `RealtimeAckTracker` seam with a
  decision-table driver (no production seam was added). R1 ties the driver to the actual
  `applyEvent` source, but only CI/device execution can prove the full socket path. The XCTest bundle
  was not compiled/run on this host.
- **T1 on baseline:** T1 fails on `d3799b3` because the five tests did not exist yet; it is an
  artifact-presence check, not defect evidence. The defect evidence is S1/S2/S3/L1/L2/L3/L4/L6.
- **Tree-sitter noise:** `Session.swift` (13) and `NexusAndroidApp.swift` (20) report the same
  tree-sitter grammar errors on `d3799b3` and on the fixed tree; `AndroidCallCenter.swift` and
  `RealtimeAckContractTests.swift` parse clean. This is syntax-only; it is not a substitute for the
  Swift compiler.
- **Uncommitted tree:** the verified fixed state is uncommitted (`git status` shows the three
  task-39 production files + the QA test file + untracked `scripts/android/` and this report; an
  unrelated untracked `dist/` exists in the working tree). CI evidence for the final SHA must be
  collected after the lead commits/pushes and dispatches the iOS/Android workflows.
- **No secrets:** the Swift MLS test uses in-memory test bridges and a synthetic plaintext
  (`"retry survives"`); no real keys, tokens, or recovery keys were printed or persisted.
