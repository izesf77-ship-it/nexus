# Push troubleshooting

The queue is observable, so most problems are diagnosed from one table and the
API logs. Logs contain a short error code (e.g. `BadDeviceToken_400`), never a
device token, a payload or message text.

## Nothing is delivered

**1. Check whether a provider is configured.** Startup logs one line per
provider:

```
level=INFO msg="APNs push disabled: no credentials configured" ...
level=WARN msg="push delivery disabled: no provider configured; notifications will be queued and stay pending"
```

or, if `NEXUS_PUSH_ENABLED=false`:

```
level=INFO msg="push delivery disabled by NEXUS_PUSH_ENABLED=false; queued notifications will not be sent"
```

No provider configured is a **valid** state: rows are queued and stay `pending`.
Set `NEXUS_APNS_*` / `NEXUS_FCM_SERVICE_ACCOUNT` (see the setup docs). A
partially configured provider makes the API exit at startup with the missing
variable names — it is never silently ignored.

**2. Is the dispatcher running?** `cmd/nexus-mvp` must start it:

```go
dispatcher, err := push.NewFromConfig(push.FromEnv(), push.NewStore(pool), log)
go dispatcher.Run(ctx)
```

If it was never wired, rows accumulate in `pending` forever. A disabled
dispatcher logs `push dispatcher idle: no provider configured; queued
notifications stay pending`.

**3. Are there rows at all?** `notify` is best-effort and must be called by the
message/call integration points. Enqueue is silent; the only clue that
`NotifyChatMessage` was called is the row count:

```sql
SELECT status, count(*) FROM push_notifications GROUP BY status;
SELECT id, kind, status, attempts, last_error, next_attempt_at, created_at
FROM push_notifications ORDER BY id DESC LIMIT 20;
```

**4. Are there tokens for the recipient devices?**

```sql
SELECT device_id, provider, environment FROM push_tokens;       -- alert tokens
SELECT device_id, provider, environment FROM push_voip_tokens;  -- PushKit tokens
```

Registered devices without a token row never produce a send: the dispatcher
marks the notification `dead` with `token_missing` (the client has not called
`PUT /v1/devices/{id}/push-token` or the token was invalidated earlier).

## Row states and their meaning

| status | meaning | next step |
| --- | --- | --- |
| `pending` | waiting for `next_attempt_at` (or no provider configured) | check provider config/`attempts` |
| `sending` | claimed by a worker right now | if it stays for minutes, the worker died; stale recovery requeues it within `NEXUS_PUSH_STALE_AFTER` (default 2m) |
| `sent` | provider accepted the request | done |
| `failed` | transient failure, retry scheduled in `next_attempt_at` | wait; `last_error` has the code |
| `dead` | gave up after `NEXUS_PUSH_MAX_ATTEMPTS` or permanent error | see `last_error` and table below |

Stuck rows left by a killed worker are recovered automatically; to force it:

```sql
-- inspect, then (if the age says it is really stale) requeue:
UPDATE push_notifications
SET status = 'pending', claimed_at = NULL, attempts = GREATEST(attempts - 1, 0),
    next_attempt_at = now()
WHERE status = 'sending' AND claimed_at < now() - interval '5 minutes';
```

Do not requeue `sent` rows to "resend": that would buzz twice (use a new event
id if a re-send is genuinely wanted).

## APNs

| `last_error` code | cause | fix |
| --- | --- | --- |
| `token_invalid` (410 `Unregistered`) | app uninstalled/token revoked | token row deleted automatically; client re-registers on next launch |
| `BadDeviceToken_400` | token belongs to the other environment or app; or the token is garbage | check `NEXUS_APNS_ENVIRONMENT` vs the build, `NEXUS_APNS_TOPIC` vs bundle id. **The token is intentionally kept**: a config error must not delete a valid token |
| `DeviceTokenNotForTopic_400` | token registered for a different bundle id/topic | align `NEXUS_APNS_TOPIC`, re-register token |
| `InvalidProviderToken_403` / `ExpiredProviderToken_403` | `.p8`/Key ID/Team ID mismatch; clock skew; JWT older than 1h | verify `NEXUS_APNS_KEY_ID`, `NEXUS_APNS_TEAM_ID`, the `.p8` file; the server refreshes the JWT every 50 min, check server clock |
| `TooManyRequests_429` / `ServiceUnavailable_503` / 5xx | Apple throttling/temporary outage | automatic backoff; nothing to do |
| `network` / `timeout` | server cannot reach `api.push.apple.com` (TLS egress blocked, DNS, proxy) | allow outbound TCP 443 to Apple; APNs requires HTTP/2 (Go uses ALPN h2) |
| `payload_rejected` | a bug or an old row with content-ish payload | inspect code; the payload builders only emit opaque ids |
| `not_configured` | provider disabled at send time | configure APNs; rows are released, not burned |

Specific symptoms:

- **Every send is `BadDeviceToken` right after setup**: production/sandbox
  mismatch is the first suspect. Development/sideload-signed builds are
  `sandbox`; App Store/TestFlight distribution builds are `production`.
- **No visible alert, but `sent`**: the app is in the foreground, or the device
  has notifications disabled, or the generic `New message` alert was suppressed
  locally. The server cannot tell.
- **Calls do not ring but messages arrive**: the device has no PushKit token,
  or it has one and the call push is silent (`apns-push-type=voip`) — the app
  must report the call through CallKit. Check `push_voip_tokens` for the device
  and the registration body (`voip:true`).
- **Unsigned IPA**: APNs cannot work without a signed binary with the
  `aps-environment` entitlement; PushKit additionally needs the VoIP background
  mode. Do not chase server logs for such builds.
- **Wrong topic after renaming the bundle**: `NEXUS_APNS_TOPIC` is the source of
  truth for the alert topic, and `<topic>.voip` for PushKit. Re-register tokens
  after changing it.

## FCM

| `last_error` code | cause | fix |
| --- | --- | --- |
| `token_invalid` / `UNREGISTERED` (404) | app uninstalled/token cleared | token deleted automatically; client re-registers on next launch |
| `unauthorized_401` / `unauthenticated_401` | OAuth token rejected; service account key revoked/clock skew | check the JSON file, server clock; the provider drops its cached token and retries |
| `permission_denied_403` | service account lacks **Firebase Cloud Messaging API Admin** | grant the role, redeploy key |
| `oauth_rejected` | `invalid_grant`/bad service account/`aud` | verify the JSON is a service account (not an OAuth client), re-download the key |
| `oauth_network` / `oauth_timeout` | cannot reach `oauth2.googleapis.com` | allow outbound 443 to Google |
| `http_404` (no `UNREGISTERED`) | wrong project id or endpoint | `NEXUS_FCM_PROJECT_ID` vs the service account/project |
| `INVALID_ARGUMENT_400` | malformed message/token (`http_400`) | usually a token registered with the wrong provider string; ask the client to re-register |
| `rate_limited_429` / `UNAVAILABLE_503` | Google throttling/outage | automatic backoff |
| `not_configured` | provider disabled at send time | configure FCM; rows are released |

- **`sent` but nothing appears on Android**: this is expected for data-only
  messages until the app builds a local notification in
  `FirebaseMessagingService`. The payload has no `notification` block by design
  (ADR-0009). Verify with a push-notification debugging tool that the app's
  `onMessageReceived` runs.
- **HTTP v1 vs legacy**: an `AAAA...` server key in the config is not used; the
  provider needs the service account JSON.

## Duplicate notifications

- The idempotency key is unique per `(kind, device, event id)`. Replaying the
  same message/call event does not create a second row.
- A retry after a network timeout **can** produce a second provider request
  (the provider may have accepted the first one). APNs collapses duplicate
  `apns-id`-less pushes only if `apns-collapse-id` is used; the current
  implementation does not set a collapse id, so a rare duplicate is possible on
  ambiguous network failures. Clients dedupe by `message_id`/`call_id` from the
  payload.
- Multiple devices of one user receive one notification each; the sending
  device is excluded.

## Privacy: why notifications look generic

`New message` / `Incoming call` / `Missed call` and no sender name is the
product contract from ADR-0009: provider payloads are visible to Apple/Google
and on the device lock screen. The client fetches and decrypts the content
after a push. If a notification "should say who wrote", that is a client-side
decision after fetch, not a server payload change.

## No credentials here

This checkout has no real APNs key or FCM service account. Providers can be
tested without real network:

```bash
go test ./internal/push -count=1
```

uses in-process fake APNs (TLS + HTTP/2) and FCM (OAuth2 + JSON) servers. The
SQL path needs a migrated scratch database:

```bash
NEXUS_TEST_DATABASE_URL='postgres://postgres@127.0.0.1:55432/nexus_push_test?sslmode=disable' \
  go test ./internal/push -run TestSQL -count=1
```

## Health and counters

`Dispatcher.Status()` reports `apns`/`fcm` configured flags (safe for a health
endpoint). `Dispatcher.Stats()` returns `claimed/sent/retried/dead/skipped`
counters. Both are process-local; for fleet-wide numbers use the SQL aggregates
above.
