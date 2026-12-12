# APNs setup (HTTP/2, token-based auth)

This document is the exact procedure for enabling Apple Push Notifications.
The server talks to APNs directly over HTTP/2 with an ES256 JWT signed by a
`.p8` auth key. No APNs certificate is needed.

Two iOS push channels exist and they use **different device tokens**:

| channel | iOS API | server table | `voip` in registration |
| --- | --- | --- | --- |
| alert / visible notification | `UNUserNotificationCenter` | `push_tokens` | `false` |
| PushKit / CallKit VoIP | `PKPushRegistry` | `push_voip_tokens` | `true` |

## Environment variables

| variable | required | example | notes |
| --- | --- | --- | --- |
| `NEXUS_APNS_KEY_PATH` | yes | `/etc/nexus/AuthKey_ABC123DEFG.p8` | file path on the server; readable by the API process only (`chmod 600`) |
| `NEXUS_APNS_KEY_ID` | yes | `ABC123DEFG` | 10-character Key ID from the Apple Developer portal |
| `NEXUS_APNS_TEAM_ID` | yes | `XY1234ABCD` | 10-character team id (Membership details) |
| `NEXUS_APNS_TOPIC` | yes | `com.nexus.messenger` | app bundle id. The server appends `.voip` for PushKit |
| `NEXUS_APNS_ENVIRONMENT` | yes | `sandbox` or `production` | no default on purpose; must match the signed build |
| `NEXUS_APNS_ENDPOINT` | no | `https://api.sandbox.push.apple.com` | test/staging override; normally leave empty |

Endpoint selection when `NEXUS_APNS_ENDPOINT` is empty:

- `sandbox` → `https://api.sandbox.push.apple.com`
- `production` → `https://api.push.apple.com`

APNs is enabled when all five required variables are present. A partially
configured APNs block is a startup error listing the missing variables; it is
never silently ignored. With none set, APNs is reported as disabled and rows
stay queued (see TROUBLESHOOTING.md).

## 1. Apple Developer portal

1. Sign in to <https://developer.apple.com/account> with the team account.
2. **Certificates, Identifiers & Profiles → Identifiers → App IDs**: the App ID
   for the app must have the **Push Notifications** capability enabled
   (edit the App ID, tick Push Notifications, save).
3. **Keys → +**: create a key, tick **Apple Push Notifications service (APNs)**,
   continue, register. The Key ID (e.g. `ABC123DEFG`) is shown.
4. Download the `.p8` file. Apple lets you download it **once**; store it in a
   secret manager. Do not commit it.
5. Team ID: **Membership details** page (e.g. `XY1234ABCD`).

The same key can be used for sandbox and production and for both the alert and
VoIP topics; it is the Apple *environment* that differs.

## 2. Server setup

```bash
install -d -m 700 /etc/nexus
install -m 600 AuthKey_ABC123DEFG.p8 /etc/nexus/AuthKey_ABC123DEFG.p8
```

In the server's environment (e.g. systemd `Environment=` or the docker secret
file mount):

```bash
NEXUS_APNS_KEY_PATH=/etc/nexus/AuthKey_ABC123DEFG.p8
NEXUS_APNS_KEY_ID=ABC123DEFG
NEXUS_APNS_TEAM_ID=XY1234ABCD
NEXUS_APNS_TOPIC=com.nexus.messenger
NEXUS_APNS_ENVIRONMENT=production
```

Start the API. Expected log lines from `push.BuildProviders`:

```
level=INFO msg="APNs push enabled" environment=production topic=com.nexus.messenger
level=INFO msg="FCM push disabled: no credentials configured" ...
```

Then a dispatcher line (or a warning if no provider at all):

```
level=INFO msg="nexus-mvp listening" ...
```

If you see `push: APNs is partially configured; missing NEXUS_APNS_ENVIRONMENT
(sandbox or production)` the API exits at startup: fix the environment, do not
work around it.

### Verify without sending anything to users

- `NEXUS_PUSH_ENABLED=false` while preparing infrastructure: the queue still
  accepts rows but the dispatcher idles, so nothing is sent and nothing is
  lost.
- Query the queue as described in TROUBLESHOOTING.md; `status=sent` proves the
  dispatcher/reachability path, `last_error` names the Apple reason otherwise.

## 3. iOS client side

### Alert token

1. In Xcode, target → Signing & Capabilities → add **Push Notifications**.
2. `UNUserNotificationCenter.requestAuthorization` then
   `UIApplication.registerForRemoteNotifications()`.
3. `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)` gives the
   APNs token as `Data`; hex-encode it (lowercase, no separators) and send:

```json
PUT /v1/devices/{device_id}/push-token
{"provider":"apns","token":"<hex device token>","environment":"sandbox","voip":false}
```

`environment` must match the build: development/sideload-signed builds use
`sandbox`, App Store/TestFlight distribution builds use `production`. A
mismatch produces `BadDeviceToken` for every send (the token is kept, not
deleted).

### PushKit token (calls)

1. Add the **Push Notifications** capability (the `aps-environment`
   entitlement is required) and, for handling calls, the **Background Modes →
   Voice over IP** capability and CallKit.
2. `PKPushRegistry(queue: .main)` with
   `pushRegistry.delegate = self` and `desiredPushTypes = [.voIP]`.
3. `pushRegistry(_:didUpdate:for:)` gives a **different** token. Send it as
   `{"provider":"apns","token":"<voip token>","environment":"sandbox","voip":true}`.
   Never put the PushKit token in the alert slot and vice versa.
4. The server pushes with topic `com.nexus.messenger.voip`, `apns-push-type:
   voip`, a silent payload (`{"aps":{"content-available":1},"kind":"call",...}`),
   and the app reports the call via `CXProvider.reportNewIncomingCall`.

### Unsigned builds

An unsigned IPA cannot use APNs at all: push requires the `aps-environment`
entitlement inside a signed binary, and the provisioning profile must include
the App ID with Push Notifications enabled. This repository's unsigned IPA
(`docs/stage5/UNSIGNED_IPA.md`) is for inspection/sideloading only; after
signing it gains entitlements only if the signing identity's profile has them.
PushKit adds the requirement of a signed entitlement plus the VoIP background
mode — do not expect VoIP pushes from an unsigned or self-signed build.

For the alpha channel this means: do not show "push works" in an unsigned
build. The honest state is "push unavailable for this build type".

## 4. Key rotation

1. Create a new APNs key in the Apple Developer portal (old keys can be kept
   for overlap; Apple allows two active keys).
2. Deploy the new `.p8` + Key ID (config change, restart).
3. After the old key is no longer in use, revoke it in the portal.
4. Keys are team-wide: one key serves all apps of the team.

The JWT is minted per process and refreshed every 50 minutes; there is nothing
to distribute and no certificate expiry to track.
