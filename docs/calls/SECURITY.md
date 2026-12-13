# NEXUS calls: security notes

Audience: backend reviewers, mobile client teams, operators. This document
states what is protected, by what mechanism, what is **not** protected, and
which deployment steps are security-relevant. It is written to be honest about
the alpha gaps rather than to claim a security property the code does not have.

## 1. Assets and trust boundaries

| Asset | Where it lives | Who can see it |
|---|---|---|
| LiveKit API secret | API process env (`NEXUS_LIVEKIT_API_SECRET`), LiveKit env | API operator, media host root |
| LiveKit access tokens | memory on the client + transient API responses | one device, 10 minutes |
| Call metadata (who/when/how ended) | PostgreSQL `calls`, `call_participants` | the two participants; anyone with DB access |
| Media (audio/video) | in-flight UDP/TCP between clients and SFU | clients + SFU process (see §3) |
| Chat membership, blocks, trust level | PostgreSQL, reused from messaging | backend only |

Boundaries: the client is untrusted, the network is untrusted, Docker/image
supply chain is trusted to the pinned version, and the media host is trusted in
the sense that it does not inspect or persist media (it is technically capable
of it for DTLS-SRTP traffic, §3).

## 2. Authorization

Every call route is behind `s.auth` (Bearer access token + device binding), and
then:

- **Membership:** only members of a **direct** chat can call each other. The
  check is the same `chat_members ... left_at IS NULL` predicate used for
  messages; group/system chats are refused (`calls_not_supported` /
  `system_chat`).
- **Blocks:** `isBlockedEither` — a block in either direction gives
  `403 blocked`, so a blocked person cannot ring your phone.
- **Trust:** accounts at `trust.LevelBlocked` cannot start calls
  (`403 account_blocked`). The recipient's own block decisions are covered by
  the previous point.
- **Participant scope:** `GET /v1/calls/{id}` and history are only available to
  the two participants; a non-participant gets `404`, identical to an unknown
  id. No endpoint reveals a call to a third party.
- **Busy is enforced, not advisory:** the partial unique index
  `call_participants_live_user_uniq` means a concurrent second caller cannot
  ring a phone that is already ringing; it gets `409 busy` and the callee is
  not notified.
- **State transitions are CAS-like:** `UPDATE ... WHERE status = ...` inside a
  transaction with the call row locked, so a racing accept/cancel/reject/
  timeout cannot double-apply; only one request wins and the other gets an
  error/current state.

Missing, deliberate for alpha: rate limiting on call creation (see §7).

## 3. Media confidentiality: DTLS-SRTP, not E2EE

Call media is sent over WebRTC: **DTLS-SRTP** between each client and the
LiveKit SFU. This gives:

- in-transit confidentiality and integrity (no passive eavesdropping on Wi-Fi
  or the internet);
- authentication of the SFU by certificate, of the participants by token.

It does **not** give end-to-end encryption. The SFU terminates the DTLS leg,
so the media server (and therefore root on the media host, or a compromised
LiveKit build) can, in principle, access call audio/video. The NEXUS backend
never has media or media keys, but it is not an E2E design.

Consequences that must be reflected in the product/UI:

- **Do not label calls "E2EE"** in the app or marketing. The mobile call screen
  should not claim end-to-end encryption; it may say "encrypted in transit".
- **Fail-closed is a design property, not an E2EE claim.** A call without the
  MLS-derived key does not connect (no plaintext fallback), and an SDK E2EE
  rejection ends the call instead of degrading it.
- The backend does not distribute E2EE keys. LiveKit's insertable-streams E2EE
  needs a shared key between participants; the per-call key primitive from the
  MLS epoch exporter and its C ABI are implemented and tested in the Rust core,
  and the iOS media adapter now consumes that raw 32-byte key
  (`BaseKeyProvider(isSharedKey: true)`) **fail-closed**: without a key the call
  layer refuses to connect and ends the call with an explicit error instead of
  falling back to plaintext, and the call is not reported active until the SDK
  confirms E2EE (`E2EEState.ok`). The adapter also supports live key rotation
  (`updateE2EEKey` → `BaseKeyProvider.setKey` on the live provider). What is
  still missing for a shipped E2EE guarantee: the MLS-envelope handshake and the
  peer-confirmed-epoch activation gate are not routed through the chat layer yet,
  and the Android media client is still being wired into the shared call core.
  Until those boxes are checked, calls must not be labelled E2EE in product/UI;
  media is DTLS-SRTP plus, on a client that already has the MLS key,
  application-level encryption without the full rotation/confirmation lifecycle.
  See [E2EE.md](E2EE.md) §7.4/§7.5 for the scheme, threat model, integration
  contract and the honest status matrix. Nothing in the backend issues, stores
  or transports a media key.

Mitigations already in place that reduce the exposure of a compromised SFU:

- **no recording, no egress, no ingress containers** — nothing writes media to
  disk or to object storage; the image/config in `deploy/calls/` contains no
  egress service;
- the SFU container runs with `no-new-privileges`, a non-published
  signalling port, resource caps and log caps;
- media rooms are named by unguessable ULIDs and tokens are per-device.

## 4. LiveKit access tokens

`internal/mvp/call_tokens.go` implements the documented LiveKit JWT. Security
properties:

| Property | Implementation |
|---|---|
| Algorithm | `HS256` (symmetric; LiveKit accepts only HS256) |
| Issuer | `iss` = API key; LiveKit validates it against its configured keys |
| Identity | `sub` = **device id**, so one account = several explicitly known participants |
| Room scope | `video.room` = call id (unguessable ULID) |
| Permission scope | `roomJoin`, `canPublish`, `canSubscribe` only — no `roomAdmin`, `roomCreate`, `roomList`, `recorder` |
| Lifetime | exactly `exp - iat = 600 s` (the allowed ceiling), `nbf` = iat − 5 s clock skew |
| Transport | returned only in an authenticated HTTPS API response; never in a URL, never in a WS event, never logged or written to the outbox |
| Secret | read from env; used as HMAC key; no code path returns/logs it; tests assert it does not appear in the token |

Token handling gaps and their real risk:

- **No server-side revocation.** LiveKit can be configured with
  `token_revocation`, but revocation happens when the backend calls the
  LiveKit RoomService API; NEXUS does not integrate that API. A token minted
  before a device/session revocation stays valid for its own ≤10-minute
  lifetime, scoped to a single call room. If the host later adds RoomService
  integration, enable `token_revocation` (default TTL 11 min 10 s) so removing
  a participant also invalidates their token.
- **Ended calls do not invalidate tokens early.** After `end`, the token is
  still accepted by LiveKit until `exp`; with `room.auto_create: true` its
  holder could create an empty room with the old call id and be alone in it.
  This exposes no other participant's media (the peers' tokens also expire,
  and rooms are not discoverable), but it is a correctness quirk to remember.
  Candidate fixes: short TTL for join (already at the allowed maximum of
  10 min), server-side room deletion via RoomService, or disable auto_create
  and create rooms from the backend. Not implemented for alpha.
- **Key rotation:** changing `NEXUS_LIVEKIT_API_KEY/SECRET` invalidates all
  outstanding tokens (≤10 min) and must be applied to **both** the API and
  LiveKit containers, in that order with a short media interruption. There is
  no key-versioning path (LiveKit supports multiple keys; NEXUS mints with
  one).

## 5. Secret management

- Secrets never enter the repository: `deploy/calls/livekit.yaml` contains no
  keys; `docker-compose.yml` reads `NEXUS_LIVEKIT_API_KEY`/`_SECRET` from the
  operator's env file with `:?` fail-fast guards.
- `/opt/nexus/.env` must stay mode `0600`, outside the git checkout; the
  existing deployment already follows this (`docs/stage5/DEPLOY_VPS.md`).
- Generate with `docker run --rm livekit/livekit-server generate-keys`; treat
  the secret as a bearer credential to the media plane.
- Secrets are not passed to clients, not embedded in the mobile app and not
  hardcoded in docs/tests (tests generate their own throwaway values with
  `t.Setenv`).
- LiveKit's HTTP API (7880) is not published to the internet; only Caddy can
  reach it inside the docker network. This prevents unauthenticated use of the
  server API surface from outside (a valid token is required anyway, but not
  exposing it removes a whole class of probing).

## 6. Data handling and retention

- **No media, no metadata about media content**: no recordings, no
  transcripts, no SDP/ICE logs in PostgreSQL. The backend cannot read a call.
- Call metadata (`calls`, `call_participants`) is the same class as message
  metadata: necessary for the UI (call history, missed/busy indicators) and
  visible only to the participants through the API.
- Retention: call rows are kept indefinitely (no cleanup job), like messages.
  A retention policy (e.g. purge after N months) is future work; operational
  DB backups therefore contain call history metadata (never media).
- `busy` attempts are recorded as terminal rows for the caller's history; they
  contain no participant rows and no callee-visible state.
- Deleted/erased accounts cascade: `ON DELETE CASCADE` from `users`, so a
  future account-deletion job will remove their calls and participants.
- Logs: the API does not log tokens or call payloads. LiveKit logs room/identity
  ids (device ids) at `info` level; it does not log media.

## 7. Availability, abuse and DoS

What is bounded today:

- **One live call per account** (partial unique index) — a caller cannot be
  fanned out into many simultaneous rings, and a callee whose phone is already
  ringing cannot be rung by someone else.
- **Ring timeout 30 s** — a ringing room is short-lived; an unanswered invite
  frees both accounts and the SFU room.
- **Max 2 participants per LiveKit room** — even a token-abusing client cannot
  turn a 1:1 room into a group call on the 2 vCPU host.
- **Resource caps**: LiveKit `1 vCPU / 1.5 GB`, log caps, `pids_limit 512`. A
  media flood degrades calls, not the whole API/PG host.
- **TURN restrictions**: LiveKit denies relay to private/loopback/link-local
  peers by default (`allow_restricted_peer_cidrs` empty), which blocks the
  classic SSRF-via-TURN probe; per-user relay allocation caps bound one
  authenticated participant's relay usage.
- **LiveKit API not exposed**: 7880 unpublished, no admin route, no egress API.

Known gaps (accepted for closed alpha, to fix before wider release):

| Gap | Risk | Recommended fix |
|---|---|---|
| No call rate limit | a normal account can ring contacts repeatedly (notification spam), each ring costs an SFU room for 30 s | reuse `internal/abuse` with rules `call:min` (~6/min) and `call:day`; also record a violation |
| No block-at-accept re-check | if B blocks A after the invite, A's ring continues until timeout/reject | re-run `isBlockedEither` in `AcceptCall` (cheap, additive) |
| Token not revocable within 10 min | see §4 | RoomService integration + `token_revocation` |
| No notification coalescing | short ring cycles can wake a device repeatedly | push dispatcher (task-8) should collapse call invites by call id |
| TURN/TLS absent | clients behind firewalls that only allow TLS/443 cannot call; they fail honestly, no degraded fallback | add a dedicated TURN domain or use a L4 LB on 443 |
| No per-IP limits on call signalling | distributed ring spam is only bounded by per-account limits (once added) | abuse limiter is per account; consider per-IP for unauthenticated-adjacent paths |

## 8. Deployment security checklist

- [ ] Key pair generated on the host, stored in `/opt/nexus/.env` mode `0600`;
      never pasted into git, chat, CI logs or issue trackers.
- [ ] Same pair configured for the API service **and** LiveKit; URL uses `wss://`.
- [ ] 7880 not published; only Caddy reaches it over the docker network.
- [ ] Firewall opens only 7881/tcp, 3478/udp, 50000–60000/udp in addition to
      22/80/443; rollback commands kept (`deploy/calls/README.md` §3).
- [ ] `deploy/calls/livekit.yaml` is the deployed file (no recording/egress
      keys, no debug pprof, no prometheus port unless intentionally added).
- [ ] Pinned image `livekit/livekit-server:v1.13.9` (or a reviewed newer pin);
    no `latest` in production.
- [ ] `docker compose … config` shows no secrets in the rendered file you
      would share (env values are injected at run time).
- [ ] Post-deploy: create a call, verify `503 livekit_unavailable` appears when
      the API is started without keys (fail-closed behaviour), and that call
      history works without media.
- [ ] Mobile UI does not claim E2EE; it says "encrypted in transit" at most.
- [ ] Backup `/opt/nexus/.env` and DB before enabling the media plane.

## 9. Incident notes

- **Suspected token leak:** rotate the LiveKit key pair (API + LiveKit), which
  invalidates outstanding tokens within 10 minutes; check LiveKit logs for
  unexpected room joins. Media is not stored, so exposure is limited to live
  calls.
- **Abusive account ringing people:** the block relation is the immediate
  user-level mitigation; no admin call-kill endpoint exists yet (calls are not
  part of the admin moderation surface). Add per-account call limits before
  wider release.
- **Media server compromise:** rotate keys, stop `nexus-calls`, preserve
  container logs for forensics. There is no recording to leak, but live calls
  could have been intercepted.
