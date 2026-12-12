# NEXUS calls: MLS-derived end-to-end media encryption

Status: **crypto primitive implemented and tested; mobile SDK integration not
implemented and not enabled.** The Rust core derives a per-call LiveKit E2EE key
from the MLS epoch exporter and exposes it through the C ABI
(`crates/nexus-crypto`, tests in `crates/nexus-crypto/tests/call_keys.rs`).
The iOS/Android call layers do not call it yet, so a shipped call today is still
DTLS-SRTP only and every UI surface must keep saying that. See
[SECURITY.md](SECURITY.md) for the current (non-E2EE) media plane and
[ARCHITECTURE.md](ARCHITECTURE.md) for the call signalling model.

This document is the integration contract for the mobile teams. It states the
key schedule, the threat model, the key-delivery envelope, the lifecycle
(rotation/reconnect/retirement) and exactly what is proven by tests versus what
still needs devices, credentials and an Xcode/Android build.

Scope of the change: only `crates/nexus-crypto/**` and
`docs/calls/E2EE.md`. No backend, LiveKit deployment, `ios/` or `Android/`
change is part of it. Notably the **backend never distributes, stores or sees a
media key**: it only keeps carrying the same opaque MLS ciphertext it already
carries for chat.

---

## 1. Why an MLS key at all

LiveKit's insertable-streams E2EE encrypts every media frame (and data channel
frame) with AES-GCM inside the client, *before* WebRTC/DTLS and before the SFU.
Every participant must hold the same key material in its `KeyProvider`. That
key is what makes the difference between "the SFU cannot read the media" and
"the SFU terminates DTLS and can read everything" (§3 of SECURITY.md).

The NEXUS backend deliberately has no media-key path (no JWT claim, no REST
field, no WS event, no push payload, no database column). The only end-to-end
secret channel the product already has is **MLS**, so the call key is derived
from MLS state and the confirmation envelope travels inside an ordinary MLS
application message. The server keeps seeing only ciphertext.

## 2. Threat model

### 2.1 Assets

| Asset | Where it lives | Who may see it |
|---|---|---|
| Per-call media key (32 bytes) | device memory only (Rust core → platform KeyProvider) | the two call devices (and, by construction, the two accounts' MLS devices, see §2.5) |
| MLS epoch exporter secret | device memory + encrypted local MLS state | MLS group members of that epoch |
| Decrypted media | device memory (WebRTC frame cryptor) | the endpoints (and the OS, see §2.4) |
| Call metadata (who/when/kind/state) | PostgreSQL `calls` | participants, backend operators |
| LiveKit access token | device memory, ≤10 min, per device | one device + LiveKit SFU |

### 2.2 Adversaries and trust boundaries

| Adversary | Capability | Result under this design |
|---|---|---|
| Passive network | reads packets between clients and SFU | already DTLS-SRTP; with E2EE also sees only AES-GCM ciphertext |
| NEXUS backend process / DB / logs / backups | sees REST bodies, WS events, outbox, push, call rows | never sees the media key or media plaintext; envelope is MLS ciphertext it cannot open |
| LiveKit SFU / media host root / compromised LiveKit build | terminates DTLS, forwards frames | cannot decrypt: frame keys come from MLS, not from the token and not from the SFU |
| Push provider (APNs/FCM) | sees push payloads | no key, token or envelope ever placed in push (calls are signalled; E2EE bootstrap is MLS-only) |
| Third party without an MLS leaf | has the API, can guess endpoints | cannot derive: no exporter secret; call signalling is participant-scoped; cannot open MLS ciphertext |
| Removed/revoked device | was a group member, keeps old state and a LiveKit token ≤10 min | can keep decrypting *old epoch* media it already had access to; cannot derive the new epoch key after the commit, so new frames stop opening |
| Malicious call participant | is inside the call by definition | can always leak what it sees (record, screenshot, re-share its key). No protocol can prevent that |
| Compromised endpoint / OS / app sandbox escape / malicious SDK | reads process memory, keychain, logs | can read the key while the call runs and log/forward it. Out of scope for a messaging protocol; the app's job is to not make it easier (§6.5, §7) |

Trusted for the security claim: the MLS implementation (OpenMLS 0.9.x, RFC 9420),
the platform crypto RNG, the device OS keystore for the MLS storage key, and the
correctness of the client integration in §7. Untrusted: the whole server side
(API, DB, media host, push) and the network.

### 2.3 What this design protects

- **Media confidentiality and integrity against the server side**: NEXUS API,
  PostgreSQL, the LiveKit SFU/media host root, push providers and the network
  cannot read or forge call media, even if they are fully compromised while a
  call is live.
- **No key on the wire through any backend path**: no key/token in JWT claims,
  REST JSON, WS events, outbox payloads, push, logs or metrics (see §5.8).
- **Call binding**: a key derived for `(group, call, epoch)` cannot be reused for
  another call, another MLS group or another epoch (§3).
- **Forward secrecy with the MLS epoch**: every commit rotates the exporter
  secret, so a key derived now is not derivable by a device that joins or
  re-reads state later, and a removed device cannot derive the next epoch's key.
- **Fail-closed**: any derivation/verification failure means no E2EE media — and
  therefore no call at all. There is no plaintext fallback when E2EE is enabled.

### 2.4 What this design does NOT protect

- **The endpoints.** Media is decrypted on the two devices; a compromised OS,
  `os_log`/`Logcat` capture, crash dump, screen recording or a malicious build
  can expose it. Mitigations are engineering hygiene, not cryptography.
- **Metadata.** Who called whom, when, kind, duration, device ids, call state
  and the size/timing of media frames remain visible to the backend and SFU.
- **Media already decrypted or recorded**, and old-epoch frames opened before a
  rotation.
- **A malicious peer.** It holds the key by design.
- **Group calls and multi-party rooms.** This design and the current backend are
  strictly 1:1 (group/index chat calls are refused by
  `internal/mvp/calls.go` with `calls_not_supported`). Do not extend the
  1:1 derivation to a group chat blindly — see §2.5 and §3.8.
- **Post-compromise security beyond MLS commits.** MLS `self_update`/membership
  commits give PCS; the product must actually perform commits (device changes,
  periodic self-update) for that property to bite.
- **Post-quantum confidentiality.** No PQ KEM in this path (same as the chat
  group; out of scope).

### 2.5 Why a bystander in a group chat cannot derive the call key

The call key is derived from the exporter of the MLS group identified by the
call's `chat_id` (group id = chat id on the clients, see §7). Two independent
barriers stand between a group-chat bystander and the key:

1. **The call is only allowed in a direct chat.** The backend refuses calls in
   group/system chats (`internal/mvp/calls.go`), so the MLS group used for a
   call is the direct-chat group whose members are exactly the two accounts'
   devices. A member of a *group chat* is in a different MLS group (different
   `group_id`, unrelated epoch secrets, different exporter output) — they are
   not a member of the direct-chat group at all.
2. **A bystander never receives the call signalling either.** Invite/accept
   events are participant-scoped and carry the opaque `call_id`; without the MLS
   exporter secret of the direct-chat group even the right `call_id` derives
   nothing (the exporter secret is the input to the KDF).

Formally: `call_key = KDF(export_secret_epoch, label, context)`; the exporter
secret is unique per group-epoch and known only to group members. A group-chat
bystander is not in the call's group and has no path to the secret. Group
membership is the authorization boundary; the backend's "direct chats only"
rule makes that boundary identical to "call participants" for 1:1.

Two honest caveats:

- **Other devices of the same two accounts** that are in the direct-chat MLS
  group can derive the same key. That is the same principal (the account) and
  those devices can already read the chat; they also cannot join the LiveKit
  room unless the backend hands them a token (it does, for a participant account
  while the call is live — `GET /v1/calls/{id}`). For per-device call scoping,
  use the separate per-call MLS group variant in §3.8.
- **Group calls are future work.** They must not reuse the chat-group exporter:
  with N>2 accounts in the group, every account's device could derive the call
  key even if it is not in the call. The rule for group calls is §3.8: a
  dedicated per-call MLS group containing only the call's devices, or a
  per-participant key scheme; neither is implemented.

### 2.6 No plaintext fallback (hard invariant)

When E2EE is requested for a call:

- if the MLS group is not ready, the key cannot be derived, the peer's envelope
  cannot be verified or the epoch disagrees, the call is **ended with an
  explicit error** — media is never published unencrypted;
- the clients must not "fall back" by connecting without E2EE options or by
  publishing tracks before `E2EEState.ok` / the equivalent Android state;
- the UI must not say "E2EE" until the SDK confirms encryption, and must not say
  "encrypted" without qualification while calls are DTLS-only (today).

## 3. Key derivation

### 3.1 Scheme

The call key is exported from the **current MLS epoch exporter** of the call's
MLS group (the direct-chat group for 1:1 calls):

```text
call_key = MLS-Exporter(
    exporter_secret(epoch E),
    label   = "nexus-call-key-v1",
    context = "nexus-call-key-context-v1"
              || u32_be(group_id) || u32_be(call_id)
              || u64_be(E)
              || roster_digest(E),
    length  = 32 bytes)
```

`label` and `context` must be byte-identical on every participant; both are
fixed by the Rust core, so the mobile layers only pass `group_id`, `call_id` and
an optional expected epoch.

OpenMLS API: `MlsGroup::export_secret(crypto, label, context, 32)` (RFC 9420
§11 Exporter). It returns an error if the group is not active (device removed)
or if a length > 65535 is requested; the core bounds the output to exactly 32
bytes.

### 3.2 Exporter context encoding

`context` is a deterministic, versioned, length-prefixed byte string. No JSON, no
platform byte order, no map ordering:

| field | encoding |
|---|---|
| domain separator | ASCII `nexus-call-key-context-v1` (26 bytes) |
| `group_id` | `u32_be(len)` then the opaque bytes (1..=1024) |
| `call_id` | `u32_be(len)` then the opaque bytes (1..=128) |
| `epoch` | `u64_be` |
| `roster_digest` | 32 bytes, see §3.3 |

`group_id` is the MLS group id (the chat id for a direct chat; see §7.1 about
`chat_id` as UTF-8 bytes). `call_id` is the server's opaque ULID; this layer
treats it as opaque bytes (bounded to prevent abuse) and never parses it.

### 3.3 Roster digest

```text
roster_digest(E) = SHA-256(
    "nexus-call-roster-v1"
    || u32_be(member_count)
    || for each member signature key, sorted lexicographically:
         u32_be(len) || key)
```

Only the public MLS signature keys are hashed, and they are sorted, so every
member of epoch `E` computes the same digest regardless of leaf order. The
digest pins the key to the exact epoch roster: a forked group state (same epoch
number, different membership) produces a different digest and the envelope check
in §4.2 fails. It also means "add a device → key changes" even before considering
the epoch bump.

### 3.4 Confirmation tag

Key confirmation is a deterministic KDF tag, used like the MLS/TLS Finished
message to prove that both sides derived the same key for the same context:

```text
confirmation = HKDF-SHA256-Expand(
    ikm  = call_key,
    salt = none,
    info = "nexus-call-key-confirm-v1" || context(E),
    L    = 32)
```

It is **not** a MAC against another group member (any member can derive the key
and compute the tag). Its purpose is: (a) prove byte equality of the two
derivations, (b) bind the confirmation to the exact epoch/roster/call so a tag
from another context cannot be replayed, (c) turn "peer's key differs" (e.g. it
hasn't processed the latest commit) into an explicit failure instead of
undecryptable media with no diagnosis.

### 3.5 Why the exporter, and what it is NOT

- **Not the raw epoch secret.** Exporting through the KDF gives domain
  separation: the call key cannot collide with any other use of the epoch secret
  (other exporter labels, message keys, etc.). RFC 9420 §11.1 recommends exactly
  this construction. The core never touches raw epoch secrets.
- **Not `HKDF(epoch secret)` implemented locally.** OpenMLS owns the exporter so
  the key schedule stays the RFC 9420 key schedule; a second implementation would
  be a place for silent divergence and a maintenance trap.
- **Not a per-frame key.** LiveKit's frame cryptor derives per-frame keys from
  the provided call key; the exporter output is only the 32-byte call key.
- **Not reused per epoch.** Including `epoch` and `roster_digest` in the context
  is redundant with the exporter secret rotation by design (defence in depth:
  even a bug that reused an exporter across epochs cannot produce the same
  context/key).

### 3.6 Rotation and forward secrecy

- A new `epoch` (any commit: add/remove device, `self_update`, pending proposal
  merge) changes `exporter_secret` → different call key even for the same
  `call_id`. The core enforces this: exporting with an old `expected_epoch` is
  rejected with `CallKeyEpochMismatch`.
- A device that is removed cannot derive the next epoch's exporter secret, so it
  cannot derive the next call key. It may still decrypt frames it already had
  in-flight (the SDK key ring keeps the old key briefly — §5.5), but new frames
  and new data-channel messages stop opening. The LiveKit token lifetime
  (≤10 min) is irrelevant to confidentiality once the epoch rotates.
- A device that joins later cannot derive earlier epochs' call keys (same MLS
  property as chat history).

### 3.7 Key lifecycle and the process-local registry

The Rust `Client` keeps an **in-memory only** registry (`CallKeyRegistry`,
`src/call.rs`). It is deliberately not written to the encrypted MLS state file:
keys are not long-term material, and a restart re-derives them from the
persisted MLS epoch (which only works if the device is still a member of that
epoch — §5.6).

Rules enforced by the core:

| Rule | Error |
|---|---|
| `call_id` must be 1..=128 opaque bytes, `group_id` 1..=1024 | `CallKeyInvalidCallId` / `CallKeyInvalidGroupId` |
| group must exist for this client | `UnknownGroup` |
| group must be active (device is a confirmed member of the current epoch) | `CallKeyInactiveGroup` |
| group must have ≥2 members — a call has a peer, so "membership confirmed" is meaningful | `CallKeyNoPeer` |
| requested epoch must equal the group's current epoch | `CallKeyEpochMismatch` |
| after `retire_call_key(call_id)` the key is never exported/accepted again | `CallKeyAlreadyUsed` |
| the same 32-byte key must never be recorded for two different `(group, call, epoch)` triples | `CallKeyReused` |
| an epoch that has been superseded for this call is retired | `CallKeyAlreadyUsed` |

`retire_call_key` must be called by both hosts on every terminal call state
(hangup, reject, cancel, timeout, failed). One LiveKit E2EE key never outlives
its call. Re-deriving the *same* key in the *same* epoch is allowed and
idempotent (needed for app relaunch/reconnect, §5.6); the registry only adds the
fingerprint and updates the current epoch.

### 3.8 Future: separate per-call MLS group (group calls, per-device scoping)

The core API takes a generic `group_id`, so the same primitive already supports
deriving from a dedicated per-call MLS group. For group calls (or if calls must
be scoped to the two *devices* rather than the two accounts), the clients must:

1. create a fresh MLS group whose members are exactly the call's devices (a
   new group id derived from the call id, e.g. `call/<call_id>`),
2. exchange the Commit/Welcome through the direct-chat MLS application channel
   (same envelope transport idea, §5.1),
3. export the call key from **that** group's exporter with the same label and
   context (the roster digest then covers only call participants).

Not implemented: it needs product decisions (who creates the group, partial
joins, failure recovery) and N-party media semantics. Until then, do not run
group calls, and do not derive call keys from a chat group that contains
non-participants.

## 4. `CallKeyEnvelope` v1

The envelope is the control message that lets the other device confirm it has
the same key. It is **sent as the plaintext of an MLS application message**
inside the existing chat group: MLS encrypts and authenticates it, the server
only stores an opaque ciphertext row (§5.1).

### 4.1 Binary layout

All integers are big-endian. Offsets are byte offsets; variable-length fields
make `group_id_len`/`call_id_len` authoritative.

| offset | size | field |
|---|---|---|
| 0 | 4 | magic ASCII `NXEK` (`0x4E 0x58 0x45 0x4B`) |
| 4 | 1 | version = `0x01` |
| 5 | 1 | kind = `0x01` (call-key confirmation; other kinds reserved) |
| 6 | 8 | `epoch` (u64) the key was derived at |
| 14 | 2 | `group_id_len` (u16, 1..=1024) |
| 16 | 2 | `call_id_len` (u16, 1..=128) |
| 18 | `group_id_len` | MLS group id bytes |
| … | `call_id_len` | call id bytes |
| … | 32 | `roster_digest` (SHA-256, §3.3) |
| … | 32 | `call_key` (the 32-byte AES-256-GCM media key) |
| … | 32 | `confirmation` (§3.4) |

Total = `114 + group_id_len + call_id_len` bytes. The core rejects envelopes
outside `[114, 4096]` bytes and rejects any trailing bytes (no silent extension
under version 1).

### 4.2 Validation (receiver, in order)

The receiver MUST call `nexus_accept_call_key_envelope` and use the returned key
only if it succeeds. The core enforces:

1. magic/version/kind, length prefixes and exact total length (`CallKeyEnvelopeMalformed`);
2. envelope `call_id` == the call the app is setting up and `group_id` == the
   MLS group being used (`CallKeyEnvelopeMismatch`);
3. group exists, is active, ≥2 members, call not retired (`UnknownGroup` /
   `CallKeyInactiveGroup` / `CallKeyNoPeer` / `CallKeyAlreadyUsed`);
4. envelope `epoch` == the device's current MLS epoch (`CallKeyEpochMismatch`),
   so replays from older epochs are refused;
5. envelope `roster_digest` == the device's current roster digest
   (`CallKeyEnvelopeMismatch`) — rejects a forked state with the same epoch;
6. **the receiver derives the key itself** and requires, in constant time,
   `envelope.call_key == derived_key` and
   `envelope.confirmation == key_confirmation(derived_key, context)`
   (`CallKeyEnvelopeConfirmation`).

The envelope's key bytes are **never authoritative**: a receiver whose own
derivation fails does not "use the peer's key", it aborts the call. This is what
keeps the MLS epoch the single source of truth and prevents a malicious group
member from injecting a key of its choice.

### 4.3 Why the key bytes are in the envelope at all

Because the key is already derivable by every member of the MLS group at that
epoch, putting it inside the MLS-encrypted envelope adds no exposure — and it
gives a byte-exact equality proof independent of *how* each platform implements
the KDF, plus a diagnostic for "peer is on a different epoch/roster". The
confirmation tag is the real consistency proof; the key field must still match
the local derivation byte for byte (rule 6 above).

### 4.4 Replay, duplication, ordering

- MLS itself rejects a duplicated ciphertext (generation reuse), so a replayed
  envelope cannot be processed twice by the same device — the second
  `nexus_process` fails.
- The application layer must still tolerate **at-least-once delivery**: a
  re-sent envelope at the same epoch verifies idempotently and returns the same
  key (it does not "consume" anything).
- Envelopes from a *different* epoch are rejected, not queued: if the device has
  already advanced, the peer must derive at the new epoch and resend.
- Envelopes are control messages: the clients must filter them out of the chat
  history/UI (§5.1).

## 5. Delivery protocol

### 5.1 Channel: the existing MLS application message

The envelope is delivered exactly like a chat message plaintext:

- sender: `nexus_call_key_envelope(...)` → `nexus_encrypt(group_id, envelope)` →
  the resulting MLS ciphertext goes to the peer through the **existing message
  pipeline** (`POST .../messages` with the opaque MLS envelope; server stores it,
  delivers it via WS/outbox/sync with at-least-once semantics);
- receiver: the ciphertext arrives as an MLS application message, the client
  runs `nexus_process` (which the chat path already does), detects the `NXEK`
  magic on the plaintext, and calls `nexus_accept_call_key_envelope`. It must
  **not** append the envelope to the chat history or render it.

Concretely on iOS this is the existing `MLSChat` path: chat payloads travel as
`type: "mls_application"` with hex ciphertext (`ios/Nexus/Core/MLSChat.swift`);
the call-key envelope is one more application-message plaintext kind that must
be recognised before the JSON/UTF-8 chat-message branch. No server change is
required, but this client-side filtering **must** be added together with the
mobile integration (§7). A future version may add a dedicated control-message
type/outbox event so envelopes are not persisted as message rows; that is a
backend change and is out of scope here (see §8.3 for the gap).

Ordering: commits are processed before application messages by the existing
history loop (`mls_commit` first, then `mls_application`), and MLS messages carry
their epoch — a message for an epoch the device has not reached fails to decrypt
rather than being misread. The envelope's own epoch/roster checks are the second
line of defence.

### 5.2 Caller

1. `POST /v1/chats/{chat_id}/calls` returns the call (`call_id`) and the LiveKit
   token/url. The call is ringing; no media yet.
2. Ensure the MLS group for `chat_id` is usable (epoch exists, ≥2 members —
   `MLSChat.groupIsUsable` on iOS today). If not, the call cannot be E2EE: end
   it with an explicit error, do not publish media.
3. `nexus_export_call_key(handle, group_id=chat_id, call_id, NULL, &key,
   &epoch)`; then `nexus_call_key_envelope(...)` (same derivation).
4. Hand the key to the platform `KeyProvider`/frame cryptor and create the room
   **with E2EE enabled**, then connect (order matters: the SDK must not publish
   a single unencrypted frame; see §7.1/§7.2).
5. Send the envelope through MLS (step before or right after connect; it must be
   in the peer's message stream before media is trusted).
6. Keep the call in "securing" state until the peer's envelope for the same call
   and epoch verifies. Mismatch/timeout → end the call (fail closed).

### 5.3 Callee

1. Accept: `POST /v1/calls/{call_id}/accept` returns the token; the call is
   active. No media yet.
2. Same MLS readiness check. (If the accept races MLS commits, process the
   backlog first — the envelope epoch check is the safety net.)
3. Wait for/collect the caller's envelope from the MLS application stream;
   verify with `nexus_accept_call_key_envelope` → key + epoch.
4. Derive the local key the same way (`nexus_export_call_key`), create the room
   with E2EE, set the key, connect.
5. Send its own envelope (so the caller can confirm too, and so a caller that
   reconnected later can catch up).
6. Media state becomes "secure" only after E2EE is confirmed by the SDK *and*
   the peer envelope verified.

Both sides may derive before/without the peer's envelope (the exporter is local),
but a device must not treat the call as E2EE until both the SDK reports
encryption active and the peer confirmation is verified.

### 5.4 Epoch disagreement (race during call setup)

Call start can race an MLS commit (e.g. the other account added a device at the
same moment). Then one device is at epoch `E`, the other at `E+1` and the
envelopes fail with `CallKeyEpochMismatch`. Handling:

1. process pending MLS commits (sync/backlog; the chat layer already does this on
   reconnect/sync) so both reach the same epoch;
2. re-derive and resend the envelope (bounded retry, e.g. ≤3 with short
   backoff);
3. still mismatched, or a fork is reported (`CallKeyEnvelopeMismatch` roster
   difference): abort the call with an explicit "encryption setup failed" state.
   Never start media with unverified keys and never auto-join without E2EE.

### 5.5 Rotation on membership/epoch change during a call

Trigger: any MLS commit in the direct-chat group while the call is live (other
device added/removed, `self_update`, recovery flows). Both participants process
the commit, then:

1. derive the new key at the new epoch (`nexus_export_call_key` with the new
   epoch as expected value);
2. exchange envelopes at the new epoch (the peer may be mid-media; the envelope
   channel and the call are independent);
3. after verification, write the new key to the platform `KeyProvider` at the
   next key index, keep the previous index in the SDK key ring long enough to
   decode frames already in flight (LiveKit default ring size 16; contract in
   §7.3), and switch encryption to the new index;
4. retire the old epoch for the call in the Rust registry (automatic on first
   new-epoch export); never re-export or re-accept the old envelope;
5. a participant that cannot derive the new key (it was removed by the commit)
   cannot continue: the remaining participant sees the removed device stop
   decrypting new frames and must also remove it from the SFU room. There may be
   a short media gap during rotation (frames are lost, not leaked) — that is
   acceptable and must not trigger an unencrypted fallback.

Because the epoch is the rotation counter, both sides agree on the key without a
separate agreement round-trip: the envelope exchange only *confirms* it.

### 5.6 Reconnect / app restart

A call can outlive a socket, a network change, or the app process (iOS may
relaunch it). Rule: the MLS epoch is the source of truth, and the server never
holds the key.

1. Reopen the persistent MLS client (`nexus_client_open`; decrypts state with the
   storage key from Keychain/Keystore).
2. Drain/patch the message backlog (`GET /v1/sync?since_seq=`, WS backlog) and
   process all commits the device missed. If a commit removed the device, it can
   no longer derive keys — the call client must end the call for that device.
3. Fetch a fresh LiveKit token (`GET /v1/calls/{call_id}`, ≤10 min tokens).
4. Re-derive the key at the current epoch (idempotent re-export is allowed for
   the same epoch; the registry is per process and starts empty after restart).
5. Re-run the envelope handshake (both sides send; a peer that never saw the
   previous envelope now catches up). Same-epoch envelopes verify idempotently;
   different-epoch envelopes are rejected and re-derived.
6. Recreate the room with E2EE options and the key **before** connecting,
   re-publish, then resume media only after E2EE + envelope confirmation.

If the epoch advanced while the device was offline and it cannot reach the same
epoch (fork/lost state), the call fails closed. Rejoining media without the
current key is not an option.

### 5.7 Call end

On any terminal state (hangup, reject, cancel, timeout, failed) both hosts call
`nexus_retire_call_key(call_id)` and drop their `KeyProvider` reference, so the
key is gone from the frame cryptor and cannot be derived for that call again.
The registry is memory-only; if the app is killed before retiring, the risk is
only that the same `call_id` could be re-derived while the call row is already
terminal — the server never accepts media for that call id again in this
prototype (ended rooms are not reusable; auto_create/room deletion gap is in
SECURITY.md §4), and call ids are unique per call attempt.

### 5.8 Why not JWT / REST / WS metadata / push / DB

| Alternative | Why rejected |
|---|---|
| LiveKit JWT claim | The token is minted by the backend and handed to the SFU; anything in it is visible to the media plane, which is exactly the party E2EE must protect against. LiveKit tokens are also logged/traced by infrastructure and ≤10 min but server-held. |
| REST/WS response field | The backend would hold the media key in memory/logs/outbox/DB backups — compromise of the server (or an admin) would defeat E2EE. It also contradicts the product promise that the server cannot read calls. |
| WS event metadata | Durable outbox events are at-least-once and replayed via sync; keys in events end up persisted in `device_outbox`/PostgreSQL and readable by DB operators, and are retried/replayed long after the call. |
| Push payload | APNs/FCM are third parties; payloads are logged/copied by OS vendors and by our dispatcher. A key in push is the worst case (and VoIP push payload limits make it fragile). |
| Credentials/attempts ("server mints and DB stores encrypted key") | Any escrow means the server holds key material; even encrypted, the storage key would live on the same server. Not E2EE. |
| MLS app message (chosen) | Already end-to-end encrypted and authenticated, already at-least-once with ACK/sync, no new server surface, and the key is derivable from MLS anyway, so the envelope only confirms consistency. |

## 6. Rust API and C ABI

### 6.1 Rust API (`nexus_crypto::Client`)

Defined in `crates/nexus-crypto/src/call.rs`:

| Method | Purpose |
|---|---|
| `export_call_key(&mut self, group_id, call_id, expected_epoch: Option<u64>) -> Result<CallKey, Error>` | derive + validate + record; returns `CallKey` |
| `call_key_envelope(&mut self, group_id, call_id, expected_epoch: Option<u64>) -> Result<Vec<u8>, Error>` | same validation, returns the v1 envelope bytes (§4.1) |
| `accept_call_key_envelope(&mut self, group_id, call_id, envelope: &[u8]) -> Result<CallKey, Error>` | decode + verify (§4.2), returns the verified key |
| `retire_call_key(&mut self, call_id) -> Result<(), Error>` | terminal state, never re-derive (§3.7) |

`CallKey` exposes `key_bytes() -> &[u8;32]`, `epoch()`, `call_id()`,
`group_id()`, `roster_digest()`. It is `Debug`-redacted (key never printed),
zeroizes its key on drop, and is not `Clone`. The envelope builder and the
envelope's own bytes contain the key; the caller must wipe them after use.

### 6.2 C ABI (`include/nexus_crypto.h`)

All functions return `0` on success, `1` on error (`nexus_last_error()`), and
follow the existing `NexusBuf` ownership rules. `epoch_or_null` is `NULL` to
accept the current MLS epoch, or a pointer to the expected epoch (stale keys
fail with an "epoch mismatch" error); `out_epoch` may be `NULL`.

| Function | Output |
|---|---|
| `nexus_export_call_key(client, group_id, group_id_len, call_id, call_id_len, epoch_or_null, out_key: NexusBuf*, out_epoch: uint64_t*)` | 32-byte key + epoch |
| `nexus_call_key_envelope(client, group_id, group_id_len, call_id, call_id_len, epoch_or_null, out_envelope: NexusBuf*)` | v1 envelope bytes |
| `nexus_accept_call_key_envelope(client, group_id, group_id_len, call_id, call_id_len, envelope, envelope_len, out_key: NexusBuf*, out_epoch: uint64_t*)` | verified 32-byte key + epoch |
| `nexus_retire_call_key(client, call_id, call_id_len)` | — (idempotent) |
| `nexus_secure_buf_free(NexusBuf)` | zeroizes then frees (use for key/envelope buffers) |

`nexus_buf_free` remains for non-secret buffers. Key and envelope plaintext
buffers must go through `nexus_secure_buf_free`.

### 6.3 Typical C-level call sequence

```c
NexusBuf key = {0}, env = {0};
uint64_t epoch = 0;

/* 1. derive for the local KeyProvider */
if (nexus_export_call_key(c, gid, gid_len, call_id, call_id_len,
                          NULL /* current epoch */, &key, &epoch) != 0) {
    fail_closed(nexus_last_error());        /* no plaintext fallback */
}
set_key_provider(key.ptr, key.len);         /* copy; never log */
nexus_secure_buf_free(key);

/* 2. build + send the confirmation inside an MLS application message */
if (nexus_call_key_envelope(c, gid, gid_len, call_id, call_id_len, &epoch, &env) != 0) { ... }
NexusBuf wire = {0};
nexus_encrypt(c, gid, gid_len, env.ptr, env.len, &wire);  /* same message pipe */
nexus_secure_buf_free(env);
send_mls_message(wire);                     /* server sees MLS ciphertext only */
nexus_buf_free(wire);

/* 3. receiving side: after nexus_process() returned the application plaintext */
if (nexus_accept_call_key_envelope(c, gid, gid_len, call_id, call_id_len,
                                   plaintext.ptr, plaintext.len, &key, &epoch) != 0) {
    end_call_with_error(nexus_last_error()); /* verify locally-derived key failed */
} else {
    set_key_provider(key.ptr, key.len);
    nexus_secure_buf_free(key);
}

/* 4. terminal state */
nexus_retire_call_key(c, call_id, call_id_len);
```

The Rust side enforces every check in §3.7/§4.2; the C caller cannot skip them.
The FFI smoke/flow test in `tests/call_keys.rs` (`ffi_flow::ffi_call_key_sequence`)
runs exactly this sequence through the ABI for two clients and asserts the keys
are equal, the envelope verifies, a stale epoch fails and a retired call fails.

### 6.4 Error → user-facing behaviour

| Error (message prefix) | Meaning | Client action |
|---|---|---|
| `unknown group` | device never joined / lost MLS state for this chat | end call; the chat needs recovery |
| `call key: group has no confirmed call peer yet` | group < 2 members | end call (cannot be E2EE) |
| `call key: device is no longer an active member` | removed by a commit; epoch cannot be derived | end call |
| `call key: epoch mismatch` | stale key request / peer on another epoch | sync commits, retry handshake, else end call |
| `call key: envelope ...` | malformed/mismatched/bad confirmation | treat as attack or epoch divergence; sync, retry, else end call |
| `call key: already used for this call` | call retired/ended | do not start media; end call |
| anything else | internal failure | end call with a generic E2EE error |

Errors are metadata, not secrets: it is safe to log the *class* (never the key,
never the envelope bytes, never a Base64/hex/Data description of the key).

### 6.5 Key handling rules (both platforms)

- The 32-byte key exists in: Rust `CallKey` (zeroized on drop) → C buffer
  (zeroized via `nexus_secure_buf_free`) → platform KeyProvider. Keep the
  lifetime as short as possible.
- Never log/print/format, never put in crash/analytics breadcrumbs, exceptions,
  or `description` of `Data`/`ByteArray` (Swift/Kotlin `Data.description`
  prints bytes!), never write to disk, never put in UI state/`@Published`
  properties, never send back to the server.
- Platform logging plugins: redact at the call-site (`NXCallMediaLog` on iOS is
  for *state names* only, matching the existing E2EE delegate code); Android
  `Log` must not receive key material.
- LiveKit `KeyProvider.setKey` copies the bytes into the SDK; after the call you
  cannot force the SDK to zeroize, but drop the provider reference in
  `disconnect()` (the iOS adapter already does) and rotate the key if the call
  continues to matter.

## 7. Mobile integration contract

The Rust core is ready; the call layers are not. These are the exact points to
change (all outside this task's write scope), in order.

### 7.1 iOS (LiveKit Swift SDK, pinned in `ios/project.yml`)

The adapter is already prepared for a key but the call layer never supplies one:
`NXLiveKitNativeClient.connect(url:token:videoEnabled:e2eeKey: Data?)` builds
`BaseKeyProvider(isSharedKey: true)`, calls `provider.setKey(keyData:)`, passes
`RoomOptions(encryptionOptions: EncryptionOptions(keyProvider: provider))` and
only sets `isE2EEActive` after `RoomDelegate.didUpdateE2EEState == .ok`
(`ios/Nexus/Features/Calls/LiveKitClient.swift`). The missing pieces:

1. **Key provider hook**: `CallService` takes
   `NXCallE2EEKeyProvider = @MainActor (APICall) -> Data?` (default `{ _ in
   nil }`). Replace the composition-root instance (`NXApp`/`NexusApp.swift`)
   with a real provider that returns the MLS-derived key. This is a synchronous
   `Data?` return; because `CryptoBridge`/MLS work is in-process and fast, the
   provider may call a thin wrapper. If the key cannot be derived, the provider
   must **not** return `nil` silently for an E2EE-enabled call: the call service
   must abort with a visible E2EE error (fail closed). The current `nil`
   behaviour is exactly "E2EE off" and is why the UI says "E2EE нет" today.
2. **CryptoBridge additions** (`ios/Nexus/Crypto/CryptoBridge.swift`):
   - `exportCallKey(groupId: String, callId: String, expectedEpoch: UInt64?) -> (Data, UInt64)?`
   - `callKeyEnvelope(groupId: String, callId: String, expectedEpoch: UInt64?) -> Data?`
   - `acceptCallKeyEnvelope(groupId: String, callId: String, envelope: Data) -> (Data, UInt64)?`
   - `retireCallKey(callId: String)`
   with buffers freed via `nexus_secure_buf_free` (the existing wrapper uses
   `nexus_buf_free` today — the new functions need the secure variant).
3. **Envelope delivery/filtering** (`ios/Nexus/Core/MLSChat.swift`): after
   `nexus_process` returns an application plaintext, check for the `NXEK` magic
   first; if present, route it to the call-key verification path (and to the
   active `CallService` for that `call_id`) and do **not** append it to
   `messages`/history. On call start/rotation send the envelope through the
   existing `type: "mls_application"` path.
4. **Allocating the epoch check**: pass the epoch the device saw when the call
   was accepted (`nexus_export_call_key` with `NULL` gives it back) as
   `expectedEpoch` on re-derivation; never ignore an epoch-mismatch error.
5. **Group id**: the MLS group id is the chat id used by `MLSChat`
   (`groupId = chat.id`, UTF-8 bytes). Pass it to the core unchanged; `call_id`
   is `APICall.callId`. Neither is secret; neither is the key.
6. **Rotation/reconnect**: hook the MLS `didChangeEpoch`/commit processing to
   re-run the envelope handshake for the live call; hook the call state machine
   (already centralized in `CallService`) for `retireCallKey` on terminal
   states. On app relaunch during a call, recreate `CallService`/room from
   `GET /v1/calls/{id}` and re-derive (§5.6).
7. **UI**: keep the "E2EE нет / DTLS-SRTP" text until `isE2EEActive &&
   envelopeVerified`; then switch all call screens to "E2EE" in the same
   release. Never claim E2EE from "key delivered" alone.

LiveKit SDK version: `ios/project.yml` pins the package (README/CALLS.md
reference 2.21.0 and note `E2EEOptions` is deprecated in favour of
`EncryptionOptions`; the adapter already uses `EncryptionOptions`). Verify the
exact initializer/signatures against the pinned version on the build runner.

### 7.2 Android (LiveKit Android SDK — not present yet)

The Android client has no LiveKit SDK, no CallKit `ConnectionService` and no
shared `NexusCrypto` FFI wrapper yet (iOS doc: "Android-блокер"). Contract for
when it lands:

1. generate/keep a Kotlin binding of the same C ABI (JNI/UniFFI); expose the
   four call-key calls with the exact same semantics, including
   `nexus_secure_buf_free` and error strings as opaque failure classes;
2. build the room with E2EE from the start:
   `KeyProviderKeySize.BITS_256` (both sides identical; 2.32.0+ — if the pinned
   SDK predates it, both sides must use the same default), `BaseKeyProvider()`,
   `E2EEOptions(keyProvider)`, `LiveKit.create(context, options = RoomOptions(
   encryptionOptions = e2eeOptions))`, then set the key **before**
   `room.connect(url, token)`;
3. feed the key material exactly like iOS: the iOS adapter uses the raw-byte
   path (`BaseKeyProvider.setKey(keyData: Data)`); the Android SDK's
   `KeyProvider.setSharedKey(key: String, keyIndex: Int?)` performs
   `key.toByteArray()` (JSON/UTF-8), so an ASCII envelope of the 32 raw bytes is
   required to make both platforms agree. **Decide and verify one encoding on
   the pinned SDK versions**: recommended `Base64URL(no padding)` of the 32-byte
   MLS key passed as the shared-key string on both platforms, then confirm on
   devices that (a) the SDK derives the same AES key on iOS and Android and
   (b) a 128-bit vs 256-bit key-size mismatch is impossible by configuration.
   This is the single biggest integration unknown; do not ship E2EE until a
   two-device audio call proves frame interop.
4. `setSharedKey(newKey, keyIndex)` for rotation and reconnect; same key index
   rule (§7.3); `Logcat` must not see the key;
5. add the call-key control envelope filter to the shared `NexusCore` message
   path (Android uses the same Skip target for DTOs but must implement the MLS
   app-message handling itself, like the current `IOS`/Skip split).

### 7.3 LiveKit `KeyProvider` semantics (shared-key mode)

- **Shared vs per-participant**: the design uses shared-key mode
  (`BaseKeyProvider(isSharedKey: true)` on iOS; `setSharedKey` on Android). All
  room participants receive the same E2EE key. That is correct **only** if the
  room contains exactly the two call devices. The backend already scopes the
  room to a call in a direct chat and mints tokens per device for the two
  participants; the client must additionally abort if an unexpected participant
  ever appears (defence in depth) rather than letting it decrypt.
- **Include/exclude participant behaviour**: with a shared key there is no
  per-participant inclusion/exclusion; every publisher/subscriber in the room
  is included. Therefore: (a) never reuse a call id/room for a different call;
  (b) never add observers/recorders; (c) the removed-device case is solved by
  MLS epoch rotation (the removed device cannot derive the new key) and by
  removing it from the room, not by a LiveKit key-exclusion API; (d) if a
  participant joins before the key is set, its frames will not decrypt — the
  client must set the key before connect and treat `missing_key`/decrypt
  failures as fatal for the call, never as "retry without E2EE".
- **Key index / rotation**: use a deterministic index both sides compute from
  the MLS epoch, e.g. `keyIndex = epoch % keyRingSize` with the same
  `keyRingSize` (LiveKit default 16) on both platforms, and mark it current via
  `setCurrentKeyIndex`/equivalent after `setSharedKey`. Old indices stay in the
  ring long enough to finish in-flight frames; never re-add a retired key.
  Exact API names/behaviour must be verified against the pinned SDKs (blocker
  §8.3); if the SDK does not expose a manual index, rotate with the SDK default
  and treat the rotation window as a media gap.
- **Key size**: set 256-bit on both platforms when the SDK supports the choice
  (`KeyProviderKeySize.BITS_256` on Android 2.32+); otherwise both must run the
  same default. A 128-bit peer and a 256-bit peer cannot decrypt each other.
- **E2EE confirmation**: expose "encryption active" (`E2EEState.ok` /
  `E2eeManager` equivalent) to the call state machine. Key-set ≠ E2EE working.

## 8. What is proven, what is untested, what blocks it

### 8.1 Proven by `cargo test -p nexus-crypto` (this branch)

Full suite: **70 tests, 0 failed** (7 unit tests in `src/call.rs`,
14 integration tests in `tests/call_keys.rs`, 49 pre-existing crate tests).
Command: `cargo test -p nexus-crypto` (passes on this Windows checkout).

The new executable evidence (test names):

| Test | Property |
|---|---|
| `two_clients_derive_identical_key_for_same_call` | both participants derive the same 32 bytes |
| `derived_key_encrypts_media_frame_and_wrong_key_fails` | the derived key seals/opens an AES-256-GCM media frame; wrong key and wrong AAD fail |
| `key_is_bound_to_call_id` | different `call_id` → different key; cross-call envelope rejected |
| `key_is_bound_to_group` | two MLS groups, same call id → different keys; cross-group envelope rejected |
| `key_changes_after_epoch_change_and_old_key_is_rejected` | epoch change → new key; old expected epoch and old envelope rejected |
| `key_rotates_when_a_device_is_added` | membership change → key rotation; old envelope rejected |
| `unauthorized_client_cannot_derive_key` | non-member → `UnknownGroup`, cannot accept an envelope |
| `removed_device_cannot_derive_current_epoch_key` | removed device loses access after the removal commit; new key differs |
| `call_without_a_peer_is_rejected` | no peer / invalid ids fail before any MLS work |
| `envelope_round_trips_over_mls_application_message` | envelope delivered as MLS ciphertext, accepted by the peer, both directions |
| `tampered_and_malformed_envelopes_are_rejected` | bit-flip, truncation, trailing data and wrong-group envelope refused |
| `retired_call_key_cannot_be_reused` | call end retires the key; export/accept fail afterwards; new call works |
| `key_survives_app_restart_and_reconnect_rederives_it` | restart from encrypted state re-derives the same key; reconnect envelope verifies |
| `ffi_flow::ffi_call_key_sequence` | the complete C-ABI sequence two hosts run: add member, export, envelope over `nexus_encrypt`/`nexus_process`, accept, stale epoch fails, retire fails closed |

Security properties argued in §2 and enforced by the tests: domain separation
(label + context), call/group/epoch/roster binding, membership authorization,
forward secrecy on removal/rotation, fail-closed validation, memory lifetime
(redacted `Debug`, zeroize-on-drop, secure buffer free).

### 8.2 Not tested here (needs devices/credentials/CI runners)

- Real LiveKit SDK E2EE: iOS (Swift) and Android (Kotlin) `KeyProvider`
  accepting the key, frame cryptor encrypt/decrypt, iPhone↔Android interop, key
  rotation during live media, reconnection, data-channel encryption.
- The exact "key material encoding + key size + key index" contract of the
  pinned SDK versions (§7.2/§7.3) — must be verified on two devices.
- Backend/SFU cannot decrypt: follows from the design (the key never reaches
  them) and from the envelope test, but a deployed-call packet/trace check on the
  VPS would make it operational evidence.
- Absence of key material in platform logs/crash reports: needs code review of
  the mobile integration plus a runtime check (no `os_log`/Logcat grep), not
  possible in this repo-only environment.
- SFU room participant limits/enforcement under E2EE (token scoping is tested in
  the Go suite; media-room behaviour needs LiveKit).
- Real signalling path: the call events do not carry an MLS epoch today; the
  integration derives the expected epoch locally and the envelope handshake
  resolves races. A future backend `mls_epoch` field could shorten the race
  window (not required, and not part of this task).
- Xcode/Android builds: no macOS runner, no Android SDK/toolchain, no Apple/
  Google signing or devices in this environment.

### 8.3 Blockers before users may be told calls are E2EE

1. **Mobile integration not implemented** (iOS key-provider closure + envelope
   filtering + CryptoBridge methods; Android has no LiveKit SDK at all). This is
   the gating blocker: the Rust/FFI piece is ready, the call layer is not.
2. **Cross-platform key-material encoding and key-size parity** must be verified
   on the pinned LiveKit SDK versions with a two-device call; if the SDKs cannot
   be made to agree, the fallback is a custom KeyProvider implementation on both
   platforms (allowed by LiveKit: "For key rotation or protocols like MLS, use a
   custom key provider"), still fed from this same Rust API.
3. **Control-message delivery gap**: using `type: "mls_application"` for the
   envelope means the server persists it as an (opaque, undecryptable) message
   row and clients must filter it from history. Before wider rollout add a
   dedicated control message type/outbox event or a server-side discard rule
   (`internal/mvp`, out of scope here).
4. **Removed-device path needs LiveKit token revocation / room removal** for
   full immediate exclusion (SECURITY.md §4): without it the removed device keeps
   a joinable room for ≤10 min, though it cannot decrypt new-epoch media.
5. **No device/credential access in this environment** for the LiveKit SFU,
   APNs/FCM or store builds; no media-plane deployment is part of this change.
6. Until 1–2 are done and verified, the UI must keep the current honest text:
   media is WebRTC DTLS-SRTP and **not** E2EE.

### 8.4 Enablement checklist (when mobile integration starts)

- [ ] iOS: `NXCallE2EEKeyProvider` returns the MLS key and aborts (does not
      return `nil`) on derivation failure; `CallService` ends the call on error.
- [ ] iOS: CryptoBridge exposes the four FFI calls, secure-frees buffers, and has
      a unit test for the `NXEK` filter in `MLSChat`.
- [ ] Envelope is filtered out of chat history on both platforms.
- [ ] Key handshake verified before media: both sides reach the same epoch and
      `accept_call_key_envelope` succeeds before `isE2EEActive`/UI flips to
      "E2EE".
- [ ] Two-device (iOS↔iOS, iOS↔Android) audio and video call with LiveKit E2EE
      active; SFU-side capture shows undecryptable frames; logs grepped for key
      material (none).
- [ ] Rotation test: add a device to the chat MLS group mid-call → both sides
      rotate and media recovers; removed device loses new-epoch media.
- [ ] Reconnect test: airplane mode/relaunch mid-call → key re-derived,
      handshake re-run, media recovers, no plaintext window.
- [ ] Call end retires the key; the same call id cannot be reused.
- [ ] UI copy changed everywhere only after all of the above; SECURITY.md §3 and
      ARCHITECTURE.md §10 updated at the same time.

## 9. Files, references, change list

Changed in this task (uncommitted, branch `release-alpha` @ `b4e9e27`):

| Path | Change |
|---|---|
| `crates/nexus-crypto/src/call.rs` | **new**: exporter derivation, context/roster/confirmation, v1 envelope codec, process-local lifecycle registry, unit tests for codec/registry |
| `crates/nexus-crypto/src/lib.rs` | `pub mod call`, ten `Error` variants for call keys, `Client.call_keys` field (memory-only, not persisted), init in `new/create/open` |
| `crates/nexus-crypto/src/ffi.rs` | five new C ABI calls (`export_call_key`, `call_key_envelope`, `accept_call_key_envelope`, `retire_call_key`, `secure_buf_free`) |
| `crates/nexus-crypto/include/nexus_crypto.h` | declarations + contract comments for the above |
| `crates/nexus-crypto/tests/call_keys.rs` | **new**: 14 integration tests incl. the full C-ABI flow |
| `crates/nexus-crypto/Cargo.toml` | test-only dev-deps (`aes-gcm`, `serde_json`) |
| `docs/calls/E2EE.md` | this document |

References:

- RFC 9420 (MLS), §11 Exporter; OpenMLS 0.9 `MlsGroup::export_secret`.
- [LiveKit E2EE get-started](https://docs.livekit.io/transport/encryption/start/),
  [custom key providers](https://docs.livekit.io/transport/encryption/start/#custom-key-provider)
  (rotation/MLS explicitly supported via a custom key provider),
  Android [`KeyProviderKeySize`](https://docs.livekit.io/reference/client-sdk-android/livekit-android-sdk/io.livekit.android.e2ee/-key-provider-key-size/index.html).
- [ADR-0005 MLS](../adr/0005-mls.md), [SECURITY.md](SECURITY.md) (current media
  plane), [ARCHITECTURE.md](ARCHITECTURE.md) (call signalling/state machine),
  `ios/CALLS.md` (current "no E2EE" product statement).
