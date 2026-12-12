# Push delivery architecture

Status: implementation in `internal/push` + `migrations/0021_push.sql`.
Tests: `go test ./internal/push` (providers and dispatcher are tested against
fake APNs/FCM servers; the SQL tests need `NEXUS_TEST_DATABASE_URL`).

Related documents:

- `docs/adr/0009-push-privacy.md` — the rule this package exists to enforce:
  the provider payload never carries message content.
- `docs/push/SETUP_APNS.md`, `docs/push/SETUP_FCM.md` — credentials.
- `docs/push/TROUBLESHOOTING.md` — symptoms and fixes.

## Why a queue

A push send is a network call to Apple/Google that can take seconds and can
fail for reasons that have nothing to do with the message. It must not be part
of the HTTP request that sends a message:

1. The message transaction commits first, then rows are written to
   `push_notifications`, one per recipient device.
2. Dispatcher workers pick rows up and call the providers.
3. Transient failures are retried with exponential backoff; a row that cannot
   be delivered becomes `dead` with a short code.

Consequences: a dead push provider cannot slow down or fail `POST
/v1/chats/{id}/messages`, and the delivery state of every notification is
observable in one table.

## Components

```
API code (internal/mvp)
  │  push.Service.NotifyChatMessage / NotifyCall
  ▼
push_notifications  ◄── push.Store.Enqueue (idempotent per event+device)
  │
  │  FOR UPDATE SKIP LOCKED claim
  ▼
push.Dispatcher (N workers, safe across API instances)
  │
  ├── *push.APNs  HTTP/2 + ES256 JWT + .p8 key
  └── *push.FCM   HTTP v1 + OAuth2 service account
```

| File | Contents |
| --- | --- |
| `internal/push/push.go` | `Notification`, `Kind`, `Token`, `Job`, `Provider`, registration validation |
| `internal/push/payload.go` | provider-agnostic payload builders; the only place alert text exists |
| `internal/push/store.go` | PostgreSQL queue + recipient lookups + token registration helpers |
| `internal/push/service.go` | integration helpers for API code (message sent, call invite/missed) |
| `internal/push/dispatcher.go` | claim loop, retry/backoff, token invalidation, stale recovery |
| `internal/push/apns.go` | APNs HTTP/2 provider, generic alerts and silent VoIP pushes |
| `internal/push/fcm.go` | FCM HTTP v1 provider, data-only high-priority messages |
| `internal/push/config.go` | `FromEnv`, `BuildProviders`, `NewFromConfig` |
| `internal/push/jwt.go` | ES256/RS256 JOSE signing, key loading (standard library only) |
| `internal/push/errors.go` | `DeliveryError` with safe codes; error classification |

## Database schema

`push_notifications` (migration `0021_push.sql`):

| column | meaning |
| --- | --- |
| `id` | `bigserial` primary key |
| `user_id`, `device_id` | recipient; cascade-deleted with the account/device |
| `kind` | `message`, `call`, `missed_call` |
| `chat_id`, `message_id`, `call_id` | opaque ids only; no content |
| `payload` | jsonb copy of the safe dictionary (`kind`, opaque ids) |
| `status` | `pending` → `sending` → `sent` / `failed` → `dead` |
| `attempts` | incremented on every claim |
| `idempotency_key` | unique; derived or caller-supplied |
| `next_attempt_at` | when the row becomes claimable again |
| `claimed_at` | lease timestamp; used to recover crashed workers |
| `last_error` | short safe code, never a raw provider body |
| `created_at`, `sent_at` | timestamps |

Indexes:

- partial `(next_attempt_at, id) WHERE status IN ('pending','failed')` — the
  claim query;
- partial `(claimed_at) WHERE status = 'sending'` — stale claim recovery;
- `(user_id, created_at DESC)`, `(device_id, created_at DESC)` — support;
- partial `(created_at) WHERE status IN ('sent','dead')` — retention purge.

The schema also enforces privacy in depth: `payload` must be a JSON object and
may not contain content-like keys (`text`, `body`, `title`, `ciphertext`,
`plaintext`, `key`, `keys`, `mls`, `message`, `content`). A kind/refs `CHECK`
prevents a message row without a message id and a call row without a call id.

### Idempotency

`Enqueue` returns `(id, created, error)` and uses
`INSERT ... ON CONFLICT (idempotency_key) DO NOTHING`. Replaying the same event
for the same device returns the existing row and `created=false`; a retried
HTTP request cannot produce a second buzz.

Default key derivation (`Notification.Key`):

```
message:     "message:"     + device_id + ":" + message_id
call:        "call:"        + device_id + ":" + call_id
missed_call: "missed_call:" + device_id + ":" + call_id
```

The device is part of the key because one event becomes one row per device.
A caller that needs a different dedupe window can set `IdempotencyKey`
explicitly.

### Claiming and multi-instance safety

```sql
WITH candidate AS (
    SELECT id FROM push_notifications
    WHERE status IN ('pending','failed') AND next_attempt_at <= now()
    ORDER BY next_attempt_at, id
    LIMIT $1
    FOR UPDATE SKIP LOCKED
), claimed AS (
    UPDATE push_notifications p
    SET status='sending', claimed_at=now(), attempts=p.attempts+1
    FROM candidate c WHERE p.id = c.id
    RETURNING ...
)
SELECT ..., t.provider, t.token, t.environment, t.voip
FROM claimed c
LEFT JOIN push_tokens t ON t.device_id = c.device_id
ORDER BY c.id;
```

`SKIP LOCKED` means any number of workers in any number of API instances can
run without taking the same row. A row whose device has no token comes back
with `Token == nil` and the dispatcher marks it `dead` with `token_missing`.

If a worker dies after claiming and before marking, the row stays `sending`.
The maintenance loop calls `RequeueStale(staleAfter)` (default 2 minutes) which
returns it to `pending` and decrements `attempts`.

## Retry policy

`Backoff(attempt)` = `base * 2^(attempt-1)`, capped at `max`, deterministic:

| attempt | delay (defaults) |
| --- | --- |
| 1 | 15 s |
| 2 | 30 s |
| 3 | 1 min |
| 4 | 2 min |
| 5 | 4 min |
| 6 | 8 min |
| 7 | 16 min |
| 8+ | 30 min (max) |

After `NEXUS_PUSH_MAX_ATTEMPTS` (default 8) the row becomes `dead`. Dead and
sent rows are purged after `NEXUS_PUSH_RETENTION` (default 30 days).

Error classification (see `internal/push/errors.go`):

| provider result | dispatcher action |
| --- | --- |
| success | `sent` |
| transient (network, timeout, 429, 5xx) | retry with backoff, then `dead` |
| APNs 410 `Unregistered`; FCM `UNREGISTERED` | delete the token row, mark `dead` (`token_invalid`) |
| APNs 400 `BadDeviceToken`/`DeviceTokenNotForTopic`, 403 | `dead`, **token kept**: usually an environment/topic/key configuration error |
| provider not configured (`ErrNotConfigured`) | `Release` the row (pending, attempt not consumed), never `sent` |

"Never fake success": without credentials the dispatcher does not claim at all
and a caller invoking `DispatchOnce` gets `ErrNotConfigured`; queued rows stay
pending until the operator configures a provider.

## Payload privacy contract

ADR-0009 is enforced by construction: `Notification` has no content fields, the
builders only read `Kind`, `ChatID`, `MessageID`, `CallID`, and alert text is
one of three generic strings (`New message`, `Incoming call`, `Missed call`),
title always `NEXUS`. There is no sender name and no preview.

APNs alert (message example, `apns-push-type: alert`, topic = bundle id):

```json
{
  "aps": {
    "alert": {"title": "NEXUS", "body": "New message"},
    "sound": "default",
    "content-available": 1,
    "mutable-content": 1
  },
  "kind": "message",
  "chat_id": "01J...",
  "message_id": "01J..."
}
```

APNs VoIP (`apns-push-type: voip`, topic = `<bundle>.voip`, only for `kind=call`
when the device registered a PushKit token):

```json
{"aps": {"content-available": 1}, "kind": "call", "chat_id": "01J...", "call_id": "01J..."}
```

FCM HTTP v1 (data-only, `android.priority=high`, no `notification` block):

```json
{
  "message": {
    "token": "<fcm token>",
    "data": {"kind": "message", "chat_id": "01J...", "message_id": "01J..."},
    "android": {"priority": "high"}
  }
}
```

The client fetches and decrypts after a push. A visible notification on iOS
shows the generic body; Android must build a local notification from `data`
(data-only messages are not rendered by Google Play services).

## Token model

Two tables, because one iOS device has two independent tokens:

- `push_tokens` — the alert token (`UNUserNotificationCenter`), primary key
  `device_id`, columns `provider`, `token`, `environment`
  (`sandbox|production`).
- `push_voip_tokens` — the PushKit token (`PKPushRegistry`), primary key
  `device_id`, same columns. Kept separate because `push_tokens.device_id` is
  the primary key and the existing handler upserts with
  `ON CONFLICT (device_id)`; a boolean `voip` column on `push_tokens` could not
  hold two tokens per device without breaking that handler.

Token selection at claim time: `kind='call'` prefers the PushKit token (wake the
app, show CallKit) and falls back to the alert token. `message` and
`missed_call` always use the alert token.

Invalidation: the dispatcher deletes only the token kind the provider rejected
(`InvalidateToken(deviceID, voip)`); the other token survives. A deleted token
is re-registered by the client on next launch.

### Registration contract for the API (integration point)

The current handler `PUT /v1/devices/{id}/push-token` in `internal/mvp/server.go`
accepts only `provider` + `token`. Extend it to this body (backwards
compatible: new fields are optional defaults):

```json
{
  "provider": "apns",
  "token": "<device token, >= 16 chars>",
  "environment": "sandbox",
  "voip": false
}
```

- `environment`: optional, default `production`; must be `sandbox` or
  `production` when present. Only meaningful for APNs; must match the build.
- `voip`: optional, default `false`. `true` routes the token to
  `push_voip_tokens`. `true` with `provider=fcm` is rejected.
- Response: `200 {"status":"ok"}`; validation failure:
  `400 invalid_request`; device mismatch: `403 forbidden` (unchanged).

Handler sketch (main app change, not part of `internal/push`):

```go
req.Environment = defaultIfEmpty(req.Environment, "production")
if err := push.ValidateRegistration(req.Provider, req.Token, req.Environment, req.VoIP); err != nil {
    writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
    return
}
if req.VoIP {
    err = s.pushTokens.UpsertVoIPToken(ctx, deviceID, req.Provider, req.Token, req.Environment)
} else {
    err = s.pushTokens.UpsertPushToken(ctx, deviceID, req.Provider, req.Token, req.Environment)
}
```

`DELETE /v1/devices/{id}/push-token` should call
`pushStore.DeletePushTokens(ctx, deviceID)` so a logout removes both tokens.

## Wiring into cmd/nexus-mvp

`internal/push` never starts itself. In `cmd/nexus-mvp/main.go`:

```go
pushCfg := push.FromEnv()
pushStore := push.NewStore(pool)
pushService := push.NewService(pushStore, log) // pass into mvp.Config/Server
dispatcher, err := push.NewFromConfig(pushCfg, pushStore, log)
if err != nil {
    log.Error("push providers", "err", err) // partial credentials fail startup
    os.Exit(1)
}
go dispatcher.Run(ctx)
```

`NewFromConfig` builds the configured providers, logs which ones are disabled,
and returns a dispatcher with the env-tuned workers/backoff. With no
credentials it returns an idle dispatcher and a warning; the queue is still
safe to write to. Never log `APNsConfig`/`FCMConfig` raw: they point at secret
files. The API handlers need the `*push.Service` (and, for token registration,
the `*push.Store`) passed through `mvp.Config`; the rest of `internal/mvp` only
depends on those two small surfaces.

## Integration points in the main app

### 1. Message sent

`internal/mvp/chats.go`, `SendMessage` (after `s.delivery.Send`/`sendMLSCommitSerialized`
returns a non-duplicate result):

```go
if !res.Duplicate {
    go func() {
        if _, err := pushService.NotifyChatMessage(context.WithoutCancel(ctx),
            chatID, res.MessageID, c.DeviceID); err != nil {
            slog.Warn("push queue", "err", err)
        }
    }()
}
```

`NotifyChatMessage` resolves every current member's token-bearing active
devices (`ChatRecipients`), excludes the originating device, and enqueues one
row per device. It is best-effort: a queue failure must not turn a committed
message into an error response.

Do not call it for the system/NEXUS chat if that chat already fans out through
the system dispatcher, and do not call it for `mls_commit`/`mls_proposal`
envelopes — they are protocol traffic, not a new message.

### 2. Call invite / missed call

Call signalling is not in the server as of this migration (the iOS side owns
CallKit/PushKit). When a call event is persisted or relayed, call:

```go
// invite: ring everyone except the caller
_, err := pushService.NotifyCall(ctx, push.KindCall, chatID, callID, participantUserIDs)

// after the call ends unanswered: notify the callee
_, err := pushService.NotifyCall(ctx, push.KindMissedCall, chatID, callID, missedUserIDs)
```

The `call_id` is the idempotency reference: re-sending the same signalling
event produces no duplicate push. The iOS client receives:
`kind=call`, optional `chat_id`, required `call_id`; for a PushKit token the
push is silent (`aps.content-available=1`, no alert) and the app reports the
call through CallKit.

## Observability and operations

- `Dispatcher.Stats()` — claimed/sent/retried/dead/skipped counters.
- `Dispatcher.Status()` — which providers are configured (safe for a health
  endpoint).
- Logs contain notification id, kind, attempts, device id and a safe error
  code. They never contain device tokens, provider URLs, payloads or message
  content.
- `Dispatcher.Run` logs a warning once when no provider is configured, and the
  startup path logs one line per disabled provider with a hint.
- Useful SQL (safe columns; never select `token`):

```sql
SELECT status, count(*) FROM push_notifications GROUP BY status;
SELECT id, kind, status, attempts, last_error, next_attempt_at, created_at
FROM push_notifications WHERE status = 'failed' ORDER BY next_attempt_at LIMIT 50;
```

## What is not implemented

- No end-to-end send to Apple/Google has been executed: no credentials exist in
  this environment. Providers are covered by fake servers (HTTP/2 TLS for APNs,
  OAuth2 round-trip for FCM) and are disabled unless configured.
- Live Activity / rich notification extensions, badge counters, per-chat mute
  preferences, and delivery-time batching are not modeled; the schema can grow
  columns without changing the dispatcher contract.
- Android notification UI is the app's job (data-only payload).
