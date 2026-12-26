# FCM setup (HTTP v1, OAuth2 service account)

This document is the exact procedure for enabling Firebase Cloud Messaging. The
server uses the **HTTP v1** API with a Google service account: it signs an RS256
JWT with the account's private key, exchanges it for an OAuth2 access token, and
sends data-only messages with `android.priority=high`.

The legacy server-key API (`fcm/send`, `AAAA...`) is **not** supported.

## Environment variables

| variable | required | example | notes |
| --- | --- | --- | --- |
| `NEXUS_FCM_SERVICE_ACCOUNT` | yes | `/etc/nexus/firebase-service-account.json` | path to the service account JSON; `chmod 600`, never committed |
| `NEXUS_FCM_PROJECT_ID` | no | `nexus-prod` | overrides `project_id` from the JSON; normally leave empty |
| `NEXUS_FCM_ENDPOINT` | no | `https://fcm.googleapis.com` | test/staging override |
| `NEXUS_FCM_TOKEN_URL` | no | `https://oauth2.googleapis.com/token` | overrides `token_uri` from the JSON |

FCM is enabled when the service account path is set (or a project id/endpoint
is overridden). A path that cannot be read, invalid JSON, a missing
`private_key`/`client_email`/`project_id`, or a key that is not RSA, is a
startup error with a precise message. With no FCM variables at all, FCM is
reported as disabled and rows stay queued.

## 1. Firebase / Google Cloud console

1. <https://console.firebase.google.com>: create (or open) the project, e.g.
   `nexus-prod`.
2. Add the Android app with the same package name the APK uses
   (`com.nexus.messenger.android`); download `google-services.json` for the client
   build. The server does not use `google-services.json`.
3. Enable the HTTP v1 API: Google Cloud console → **APIs & Services → Library
   → Firebase Cloud Messaging API** → Enable. Alternatively Firebase console →
   Project settings → Cloud Messaging → *Firebase Cloud Messaging API (V1)*.
4. Create the service account: Google Cloud console → **IAM & Admin → Service
   Accounts → Create service account**, name e.g. `nexus-push`.
   - Grant the role **Firebase Cloud Messaging API Admin**
     (`roles/firebasecloudmessaging.admin`). A project Editor also works but is
     broader than needed.
   - Open the account → **Keys → Add key → Create new key → JSON**. The file is
     downloaded once.
5. Put the JSON on the server (see below). Rotate by creating a new key and
   deleting the old one after deployment.

## 2. Server setup

```bash
install -d -m 700 /etc/nexus
install -m 600 firebase-service-account.json /etc/nexus/firebase-service-account.json
```

Environment:

```bash
NEXUS_FCM_SERVICE_ACCOUNT=/etc/nexus/firebase-service-account.json
# optional / usually unnecessary:
# NEXUS_FCM_PROJECT_ID=nexus-prod
```

Start the API. Expected log lines:

```
level=INFO msg="FCM push enabled" project=nexus-prod
```

The OAuth2 access token is cached in memory and refreshed shortly before it
expires (and immediately after a 401), so there is no per-push token exchange.

## 3. Android client side

1. Add the Firebase BOM + `firebase-messaging` to the app and the downloaded
   `google-services.json` to the Android module.
2. `FirebaseMessaging.getInstance().token` (or `onNewToken`) gives the FCM
   registration token; send it after login/refresh:

```json
PUT /v1/devices/{device_id}/push-token
{"provider":"fcm","token":"<fcm registration token>","voip":false}
```

`environment` is ignored for FCM (APNs only); sending it is harmless.

3. Because NEXUS sends **data-only** messages (no `notification` block — ADR-0009),
   the app must build the notification itself:
   - foreground: `FirebaseMessagingService.onMessageReceived` receives
     `data` with `kind`, `chat_id`, `message_id`/`call_id`;
   - background: the same callback runs for data messages (with high priority),
     then the app fetches/decrypts and posts a local notification;
   - do **not** expect Google Play services to render anything.
4. `AndroidManifest.xml`: declare the `FirebaseMessagingService` and the
   `POST_NOTIFICATIONS` runtime permission on Android 13+. Doze/priority: the
   server sends `android.priority=high`, which is the strongest available hint.

The server payload always looks like this (data values are strings):

```json
{
  "message": {
    "token": "<fcm token>",
    "data": {"kind": "message", "chat_id": "01J...", "message_id": "01J..."},
    "android": {"priority": "high"}
  }
}
```

For calls the data is `{"kind":"call","chat_id":"...","call_id":"..."}` (and
`missed_call` for missed calls); Android should use a full-screen/foreground
service if it needs a ringing UI. There is no VoIP FCM token: `voip:true` is
rejected for `provider=fcm`.

## 4. Verification

- Disabled APNs/FCM is expected in development; the queue tables are still
  written. Check `push_notifications.status` (see TROUBLESHOOTING.md).
- To confirm the FCM path works end to end, send with a real device token and
  look for `status=sent` for that row plus no `last_error`.
- `NEXUS_PUSH_ENABLED=false` keeps credentials but idles delivery, useful while
  staging.

## 5. Credential rotation

1. Create a new JSON key on the same service account (or a new account with the
   same role).
2. Deploy the new file and update `NEXUS_FCM_SERVICE_ACCOUNT` (restart).
3. Delete the old key in the console.
4. The old access token stays valid inside its lifetime; a restart clears the
   cache immediately.
