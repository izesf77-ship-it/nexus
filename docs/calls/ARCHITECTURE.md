# NEXUS calls: architecture

Status: implemented in the backend, media plane staged in `deploy/calls/`
(not deployed). Calls are **1:1 audio/video in direct chats**, transport
encrypted by WebRTC DTLS-SRTP, **not** application-level E2EE in shipped builds
(see [SECURITY.md](SECURITY.md)). The client call state machine is shared by iOS
and Android: `ios/Nexus/CallsCore/NXCallService.swift` (target `NexusCallCore`
in the Skip package, compiled into the iOS app by XcodeGen); platform adapters
are bound in `ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift`.

## 1. What the backend owns, and what it does not

```
 iPhone A                     NEXUS backend (Go)                LiveKit SFU
   |                                 |                              |
   | POST /v1/chats/{id}/calls       |                              |
   |------------------------------->| membership/block/trust       |
   |                                | idempotency + busy (Postgres)|
   |                                | INSERT call + outbox event   |
   |<---- 201 {call, livekit{url,token}}                           |
   |                                 |   call.invite ----(WS)----> iPhone B
   |                                 |                              |
   |  LiveKit JWT (room = call_id, identity = device_id)           |
   |==================================== media ===================>|
   |<=================================== media ====================|
```

The backend is a **signalling and metadata** server:

- it authorizes a call, then persists only: who called whom, in which chat,
  audio or video, when it rang/started/ended and why;
- it delivers `call.invite/accept/reject/cancel/end` inside the same
  PostgreSQL transaction that changes call state;
- it mints short-lived LiveKit access tokens.

It **never** receives, proxies, records, transcodes or stores media, media
keys, SDP or ICE candidates. The LiveKit API secret stays only in the API
process environment.

## 2. Data model

Migration: `migrations/0020_calls.sql`.

`calls` (one row per call attempt, including rejected/busy ones):

| Column | Meaning |
|---|---|
| `id` | ULID, also the LiveKit room name |
| `chat_id` | direct chat the call belongs to |
| `initiator_id` | account that pressed "call" |
| `kind` | `audio` \| `video` |
| `status` | `ringing` \| `active` \| `ended` \| `missed` \| `declined` \| `busy` \| `failed` |
| `client_call_id` | client idempotency key, unique per initiator |
| `started_at` | ringing start (also history ordering key) |
| `answered_at` | when the callee accepted |
| `ended_at` / `end_reason` | terminal moment + `hangup`/`canceled`/`declined`/`timeout`/`busy` |

`call_participants` (one row per account in the call):

| Column | Meaning |
|---|---|
| `call_id`, `user_id` | PK |
| `device_id` | device that actually answered/joined (`NULL` while only invited) |
| `state` | `invited` \| `joined` \| `left` \| `declined` \| `missed` |
| `joined_at`, `left_at` | timestamps |

Two database invariants replace application-level locking:

```sql
-- idempotency: one call per (initiator, client key)
CREATE UNIQUE INDEX calls_initiator_client_call_uniq
    ON calls (initiator_id, client_call_id);

-- busy: an account can be in at most ONE live call (ringing counts)
CREATE UNIQUE INDEX call_participants_live_user_uniq
    ON call_participants (user_id)
    WHERE state IN ('invited', 'joined');
```

The second index is the atomic busy guarantee: a concurrent second call
`INSERT` violates it and the API answers `409 busy`. There is no
`SELECT ... IF NOT BUSY` TOCTOU window. Terminal states fall out of the
partial index, so ending/rejecting/timeout frees both accounts automatically.

Additional indexes serve history (`calls_initiator_started_idx`,
`calls_chat_started_idx`, `call_participants_user_idx`) and the ringing-timeout
sweeper (`calls_ringing_started_idx` partial index).

There is deliberately no media-column, no recording table and no blob path.

## 3. State machine

```
                 accept                    end
   ringing ─────────────────► active ──────────────► ended (hangup)
      │                        │
      │ reject                 └── (callee never accepted → no other exit)
      ▼
   declined (reason declined)
      │
   ringing ── cancel ───────────────────────────────► ended (reason canceled)
      │
   ringing ── 30 s without answer ──────────────────► missed (reason timeout)
      │
   ringing ── someone already live in a call ───────► busy (reason busy)
```

Every transition is a conditional `UPDATE ... WHERE id = $1 AND status = ...`
inside the same transaction that queues the WebSocket event, so a lost race
loses the whole transaction and the caller receives `409` with the truthful
current state instead of a half-applied change. Terminal rows are immutable:
the only accepted repeat operations are idempotent replays (`accept` on an
active call by the same callee, `reject` on a declined call by the same callee,
`cancel` on a canceled call by the initiator, `end` on a terminal call by a
participant).

`busy` rows are not real calls: they have no `call_participants` rows (nobody
was ever part of it) and exist only so the caller's history can honestly show
"busy".

## 4. REST API

All routes require `Authorization: Bearer <access token>` and the usual
`X-Device-Id` binding; all timestamps are RFC 3339 UTC.

### Call object (APICall)

```json
{
  "call_id": "01JCALL...",
  "chat_id": "01JCHAT...",
  "initiator_id": "01JUSER...",
  "kind": "audio",
  "status": "ringing",
  "started_at": "2026-12-12T14:00:00Z",
  "answered_at": "2026-12-12T14:00:07Z",
  "ended_at": "2026-12-12T14:02:11Z",
  "end_reason": "hangup",
  "ring_expires_at": "2026-12-12T14:00:30Z",
  "peer": { "id": "...", "username": "bobby", "display_name": "Bobby", "avatar_url": "..." },
  "livekit": {
    "url": "wss://nexus.example/livekit",
    "token": "<HS256 JWT>",
    "room": "01JCALL...",
    "identity": "01JDEVICE...",
    "expires_at": "2026-12-12T14:10:00Z"
  }
}
```

`livekit` is present only when the request is allowed to join the call
(create/accept) — and on `GET /v1/calls/{id}` while the call is live, which is
how a client rejoins and refreshes its token. `answered_at`, `ended_at`,
`end_reason`, `ring_expires_at`, `peer`, `livekit` are omitted when empty.

### `POST /v1/chats/{chat_id}/calls`

Start a call in a **direct** chat.

```json
{"kind": "audio" | "video", "client_call_id": "<uuid or ULID, <=128 chars>"}
```

| Status | Code | Meaning |
|---|---|---|
| `201` | — | created; body = APICall + `"duplicate": false` |
| `200` | — | replay of the same `client_call_id`; same call, `"duplicate": true`, fresh token, **no second invite** |
| `400` | `invalid_kind`, `invalid_client_call_id`, `invalid_request` | validation |
| `403` | `forbidden` | caller is not a member of the chat |
| `403` | `blocked` | either side blocked the other |
| `403` | `account_blocked` | caller's trust level is blocked |
| `403` | `system_chat` | the NEXUS official chat cannot be called |
| `409` | `calls_not_supported` | not a direct chat (groups are out of scope for alpha) |
| `409` | `busy` | caller already has a live call, or the callee is already rung/active in another call |
| `409` | `idempotency_conflict` | `client_call_id` reused for a different chat/kind |
| `503` | `livekit_unavailable` | LiveKit is not configured; **no token is fabricated** |

### `POST /v1/calls/{call_id}/accept`

Body optional/empty. Only the invited callee may accept. Response `200` APICall
with `status: "active"` and `livekit` credentials for the accepting device.

- replay by the same callee → `200`, same active call;
- initiator or third party → `403 forbidden`;
- call not ringing (ended/declined/missed/canceled) → `409 call_not_ringing`;
- `503 livekit_unavailable` if credentials cannot be minted.

### `POST /v1/calls/{call_id}/reject`

Body optional: `{"reason":"declined"}`. Only the callee may reject a ringing
call. Response `200` APICall `status: "declined"`, `end_reason: "declined"`.
Replay is idempotent; initiator gets `403`; wrong state gets
`409 call_not_ringing`; bad reason `400 invalid_reason`.

### `POST /v1/calls/{call_id}/cancel`

Body optional/empty. Only the initiator may cancel while ringing. Response
`200` APICall `status: "ended"`, `end_reason: "canceled"`. Replay idempotent;
an already-answered call gets `409 call_active` (use `end`).

### `POST /v1/calls/{call_id}/end`

Body optional/empty. Either participant may hang up an active call. Response
`200` APICall `status: "ended"`, `end_reason: "hangup"`. Replay and ending an
already-terminal call are idempotent `200`; a still-ringing call gets
`409 call_not_ringing` (caller should `cancel`, callee should `reject`).

### `GET /v1/calls/{call_id}`

`200` APICall for a participant; while live it carries a fresh `livekit`
object for the requesting device. Non-participants and unknown ids get the same
`404 not_found`: call existence is not leaked.

### `GET /v1/calls/history?before=<call_id>&limit=50`

Calls the account initiated or participated in, newest first. `before` is an
exclusive cursor: a `call_id` (ULID ordering) or an RFC 3339 timestamp ("calls
started before this moment"); `limit` is 1..100. Response:

```json
{"calls": [APICall...], "has_more": false}
```

`livekit` is never included in history. `busy` attempts appear as rows with
`status: "busy"`.

## 5. WebSocket signalling

Call events ride the **existing** authenticated delivery socket
`GET /v1/ws?ticket=<one-time ticket>`; there is no separate call socket. They
are sequenced, durable outbox events with the same at-least-once + ACK
semantics as `message.new`:

```json
{
  "type": "event",
  "event": {
    "seq": 42,
    "event_id": "01JEVENT...",
    "type": "call.invite",
    "chat_id": "01JCHAT...",
    "created_at": "2026-12-12T14:00:00Z",
    "payload": {
      "call_id": "01JCALL...",
      "chat_id": "01JCHAT...",
      "initiator_id": "01JUSER_A",
      "kind": "audio",
      "status": "ringing",
      "state": "ringing",
      "started_at": "2026-12-12T14:00:00Z",
      "ring_expires_at": "2026-12-12T14:00:30Z",
      "peer": {"id": "01JUSER_A", "...": "..."},
      "actor_id": "01JUSER_A"
    }
  }
}
```

| Event | Emitted when | Delivered to |
|---|---|---|
| `call.invite` | call created | all devices of the chat members except the creating device |
| `call.accept` | callee accepts | all devices of the chat members except the accepting device |
| `call.reject` | callee declines | all devices except the rejecting device |
| `call.cancel` | caller withdraws while ringing | all devices except the canceling device |
| `call.end` | hang-up **and** ringing timeout | all devices except the device that ended it; timeout goes to **all** |
| `call.busy` | — | not an event: busy is a `409` from create, no invite is emitted |

Payload is the APICall JSON plus two signalling-only fields:
`state` (alias of `status`, same value) and `actor_id` (the account that caused
the transition; `""`/absent for the server-generated timeout). `livekit`
credentials are **never** put into events, because the outbox is durable and
tokens are short-lived per device: the client gets its token from the create/
accept response or `GET /v1/calls/{id}`.

Guarantees:

- the event and the state change commit in one transaction: no "ghost" ring
  and no silently missed transition;
- duplicate invites are impossible: an idempotent create replay returns the
  stored call and queues nothing; a concurrent duplicate loses the
  `calls_initiator_client_call_uniq` race and also queues nothing;
- after a reconnect `GET /v1/sync?since_seq=` / the socket backlog replays any
  call events the device missed, in order; clients ACK them like any event;
- a client that only keeps live state can ignore stale events: the APICall
  fields (`status`, `ended_at`) make every event self-contained.

## 6. LiveKit access tokens

`internal/mvp/call_tokens.go`. Environment (API process):

| Variable | Purpose |
|---|---|
| `NEXUS_LIVEKIT_API_KEY` | LiveKit key id; JWT `iss` |
| `NEXUS_LIVEKIT_API_SECRET` | HMAC-SHA256 signing secret; **never exposed** |
| `NEXUS_LIVEKIT_URL` | what clients dial, e.g. `wss://nexus.example/livekit` |

Missing any of them → create/accept answer `503 livekit_unavailable`; no fake
token is ever produced. Token shape (verified by tests):

```json
header:  {"alg":"HS256","typ":"JWT"}
claims:  {
  "iss": "<API key>",
  "sub": "<device_id>",           // one LiveKit participant per device
  "iat": <now>, "nbf": <now-5s>, "exp": <now+600s>,
  "video": {"roomJoin": true, "room": "<call_id>",
             "canPublish": true, "canSubscribe": true}
}
```

- lifetime is exactly 10 minutes (`exp - iat = 600`, the allowed ceiling);
- `sub` is the device id, so two devices of one account are distinguishable
  participants; `room` is the call id;
- no admin grant (`roomAdmin`, `roomCreate`, `roomList`, …) is ever issued;
- a new token is minted for every create/accept/GET, so a client can always
  rejoin; the API secret is not needed client-side;
- the secret is read from process env, used as an HMAC key, and never logged,
  returned or stored (also not in `device_outbox` events).

## 7. Authorization and privacy

- Chat membership: the same `chat_members ... AND left_at IS NULL` check as
  messages; non-members get `403`, and group/system chats are refused
  (`calls_not_supported` / `system_chat`).
- Blocks in either direction → `403 blocked`.
- Trust-blocked accounts → `403 account_blocked`.
- Call reads (`GET /v1/calls/{id}`, history) are participant-scoped; call
  existence is only visible to the two participants and their history.
- The backend stores no media. Call metadata is visible only to participants;
  `peer` is resolved relative to the requesting account.
- History rows persist after the call (like messages); there is no automatic
  retention policy yet (documented gap in [SECURITY.md](SECURITY.md)).

## 8. Timeouts and crash behaviour

- **Ringing timeout: 30 s** (`Server.callRingTimeout`, default
  `30 * time.Second`). After that the call becomes `missed`
  (`end_reason: "timeout"`) and `call.end` is queued for every device of both
  accounts even if neither client sends anything.
- Timeout is enforced two ways, both idempotent:
  1. `RunCallTimeouts` background loop (2 s ticker), started from
     `cmd/nexus-mvp/main.go`;
  2. a lazy sweep in every call handler before its state check, which also
     heals a process restart where the ticker was down.
- The sweeper and a racing accept/cancel/reject serialize on the call row
  (`SELECT ... FOR UPDATE` + `WHERE status = 'ringing'`); exactly one wins and
  the loser sees the truthful terminal state.
- If the process restarts mid-call: the metadata row survives; clients rejoin
  the same LiveKit room with a fresh token from `GET /v1/calls/{id}`. Ringing
  calls that outlived the timeout are swept on the next request/tick.
- If LiveKit is down or misconfigured: call creation/acquisition fails with
  `503 livekit_unavailable`; a call that was already created keeps its
  metadata (the client sees the join fail and hangs up; no media is buffered
  server-side, because the backend never has any).

## 9. Components and files

| Path | Role |
|---|---|
| `migrations/0020_calls.sql` | `calls`, `call_participants`, busy/idempotency indexes |
| `internal/mvp/call_tokens.go` | env config, HS256 LiveKit JWT minting |
| `internal/mvp/calls.go` | REST handlers, state machine, outbox fan-out, timeout sweeper |
| `internal/mvp/server.go` | route registration (`/v1/calls/*`, `/v1/chats/{id}/calls`) |
| `internal/mvp/calls_test.go`, `call_tokens_test.go` | DB/HTTP/WS/token tests |
| `deploy/calls/` | staged LiveKit deployment (compose, config, Caddy snippet, runbook) |
| `ios/Nexus/CallsCore/` | platform-neutral call core: domain, platform protocols, REST transport and the single `NXCallService` state machine (also the Skip `NexusCallCore` target) |
| `ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift` | iOS-only assembly binding LiveKit/CallKit/AVAudioSession adapters to the shared protocols (not in the Swift package) |
| `ios/Nexus/Features/Calls/` | iOS implementations: LiveKit room adapter + E2EE key provider/rotation, CallKit manager, AVAudioSession owner, VoIP push (app-only) |
| `Sources/NexusAndroid/`, `Android/` | Android media bridge (`AndroidLiveKit`/`AndroidLiveKitCallClient`) and call UI on the same shared core |
| `docs/calls/` | this document, deployment and security notes |

## 10. Deliberate alpha limits / future work

- **1:1 direct chats only.** `call_participants` is already N-participant
  shaped, but a group call needs partial-accept semantics, per-invitee busy
  handling and much more SFU capacity than the 2 vCPU host has.
- **No E2EE claim for shipped calls yet.** Media is DTLS-SRTP only unless both
  clients install the MLS-derived shared key. The per-call key primitive and its
  C ABI are implemented/tested in `crates/nexus-crypto`; the iOS LiveKit adapter
  now builds the room with that raw 32-byte key (`BaseKeyProvider`, fail-closed
  without a key) and supports live rotation (`updateE2EEKey`), but the MLS
  envelope handshake/peer-confirmed-epoch gate is not routed yet and the Android
  client is still being wired to the shared core. The delivery/rotation contract
  is specified in [E2EE.md](E2EE.md); it is not yet a shipped E2EE guarantee.
  The backend never distributes media keys (see SECURITY.md §3).
- **No call rate limiting yet** (abuse gap): a blocked account cannot call, but
  a normal account could start calls in a loop. Recommended next step: reuse
  `internal/abuse` with e.g. "call:day"/"call:min" rules.
- **No push/CallKit wake-up integration in the backend**: task-8's push
  dispatcher can consume `call.invite`/`call.end` from the same call paths to
  wake locked phones (VoIP push).
- **No server-side LiveKit webhooks**: state is authoritative in PostgreSQL;
  LiveKit events are not needed. If recording/egress is ever wanted it is a
  separate, explicitly reviewed deployment (today prohibited).
- **No HA / no Redis**: one SFU node; a restart drops in-flight media, but not
  call history or signalling state.
