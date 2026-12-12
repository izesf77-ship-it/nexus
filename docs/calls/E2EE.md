# NEXUS calls: MLS-derived end-to-end media encryption

Status: **crypto primitive complete and tested; iOS bridge contract exposed;
mobile SDK wiring still missing — calls are not E2EE yet.** The Rust core
derives a per-call LiveKit E2EE key from the MLS epoch exporter and exposes it
through the C ABI (`crates/nexus-crypto`, tests in
`crates/nexus-crypto/tests/call_keys.rs`). `ios/Nexus/Crypto/CryptoBridge.swift`
now binds the complete ABI (derive with epoch binding, envelope build/verify,
retire, zeroization, envelope filtering) and defines the fail-closed provider
contract used by both platforms. What is still missing is the call-layer wiring:
iOS `NXCallService`/`MLSChat` do not yet perform the envelope handshake,
rotation or retirement, and the Android Kotlin LiveKit bridge has no E2EE path
at all. Therefore a shipped call today is still DTLS-SRTP only and every UI
surface must keep saying that. See [SECURITY.md](SECURITY.md) for the current
(non-E2EE) media plane and [ARCHITECTURE.md](ARCHITECTURE.md) for the call
signalling model.

This document is the integration contract for the mobile teams. It states the
key schedule, the threat model, the key-delivery envelope, the lifecycle
(rotation/reconnect/retirement), the cross-platform KeyProvider encoding, the
fail-closed provider interface, and exactly what is proven by tests versus what
still needs devices, credentials and an Xcode/Android build.

Scope of the change: only `crates/nexus-crypto/**`,
`ios/Nexus/Crypto/CryptoBridge.swift` and `docs/calls/**`. No backend, LiveKit
deployment, other `ios/` file or `Android/` change is part of it. Notably the
**backend never distributes, stores or sees a media key**: it only keeps
carrying the same opaque MLS ciphertext it already carries for chat.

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

The exact context bytes and confirmation tag are frozen byte-for-byte by
`call::tests::context_and_confirmation_match_frozen_cross_platform_vectors`
(hex known-answer vector): any accidental encoding change (length prefix width,
byte order, domain string) fails `cargo test` instead of silently breaking iOS
vs Android key agreement on a later build.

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
| a call retired *before* its first derivation is tombstoned by call id (fast reject/cancel/timeout) and stays retired | `CallKeyAlreadyUsed` |
| the same 32-byte key must never be recorded for two different `(group, call, epoch)` triples | `CallKeyReused` |
| an epoch that has been superseded for this call is retired | `CallKeyAlreadyUsed` |

`retire_call_key` must be called by both hosts on every terminal call state
(hangup, reject, cancel, timeout, failed). One LiveKit E2EE key never outlives
its call. It is a tombstone by `call_id`: a call that reaches a terminal state
*before* its key was ever derived (a rejected or cancelled call, or one whose
signalling failed) can never be set up for key derivation later in the same
process. Re-deriving the *same* key in the *same* epoch is allowed and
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
4. Hand the raw 32-byte key to the platform `KeyProvider`/frame cryptor (both
   SDKs consume the raw bytes; only the Swift→Kotlin *transport* uses base64url,
   §7.2) and create the room **with E2EE enabled**, then connect (order
   matters: the SDK must not publish a single unencrypted frame; see
   §7.1/§7.2).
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
4. Derive the local key the same way (`nexus_export_call_key`), confirm it equals
   the verified envelope key for the same epoch/roster, create the room with
   E2EE, set the raw 32-byte key, connect.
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
The retire is a per-call tombstone even when no key was ever derived: a rejected
or cancelled call that reaches a terminal state before setup cannot later be
given a key. The registry is memory-only; if the app is killed before retiring,
the risk is only that the same `call_id` could be re-derived while the call row
is already terminal — the server never accepts media for that call id again in
this prototype (ended rooms are not reusable; auto_create/room deletion gap is in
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
- Swift: `CryptoBridge` returns `NXCallKeyMaterial` (zeroizes in `deinit`;
  `zeroize()` explicitly; not printable) and releases FFI buffers with
  `nexus_secure_buf_free`. `copyRawKeyAndZeroize` returns the raw-32-byte `Data`
  the iOS SDK consumes — wipe it with `CryptoBridge.zeroize(&data)` after
  `setKey(keyData:)` copied it. For Android, `base64URLKeyString` is only a
  transport encoding of those same bytes; a Swift `String` cannot be zeroized —
  hand it to the Kotlin bridge immediately and never store/log it.
- Kotlin: base64url-decode the transport string to the raw 32 bytes, install
  them via `provider.rtcKeyProvider.setSharedKey(0, bytes)`, then zeroize the
  ByteArray. Never log/store the bytes or the transport string; do not keep the
  key in `Config` beyond `connect()`.

### 6.6 iOS `CryptoBridge` surface (implemented in this task)

`ios/Nexus/Crypto/CryptoBridge.swift` is compiled into the shared `NexusCore`
target, so the same Swift implementation is the only component that talks to
the MLS core on **both** iOS and Android (Skip Fuse). It exposes the complete
C ABI contract with fail-closed Swift semantics:

| API | Semantics |
|---|---|
| `exportCallKeyMaterial(groupId:callId:expectedEpoch:) throws -> NXCallKeyMaterial` | derive from the current MLS epoch; `expectedEpoch` pins the epoch confirmed for the call; throws `NXCallKeyError` on any failure |
| `callKeyEnvelope(groupId:callId:expectedEpoch:) throws -> Data` | build the `NXEK` v1 envelope; caller sends it as the plaintext of an MLS application message |
| `acceptCallKeyEnvelope(groupId:callId:envelope:) throws -> NXCallKeyMaterial` | verify the peer's envelope; returns the *locally derived* key (never adopts the embedded one) |
| `retireCallKey(callId:) throws` | terminal state; idempotent; also blocks a call that never derived a key |
| `exportCallKeyBase64URL(groupId:callId:[expectedEpoch:]) -> String?` | **Android transport only**: base64url-nopad of the raw key for `AndroidLiveKit.launchCall(e2eeKeyBase64URL:)`; the Kotlin bridge decodes it back to raw bytes (§7.2) |
| `acceptCallKeyEnvelopeBase64URL(groupId:callId:envelope:) -> String?` | receiving side of the handshake, same transport encoding |
| `exportCallKey(groupId:callId:) -> Data?` | legacy raw-32-bytes accessor used by `NXCallService`/`NexusApp` today — and the correct material for the iOS SDK; prefer the throwing APIs |
| `parseCallKeyEnvelope(_:) / isCallKeyEnvelope(_:) -> NXCallKeyEnvelope?` | header-only routing helper for the MLS application-message path: `groupId`, `callId`, `epoch`; the message must be filtered out of chat history and routed to the call layer |

`NXCallKeyError` is a closed enum mapped from the Rust error strings
(`groupUnavailable`, `noConfirmedPeer`, `inactiveMember`, `invalidIdentifier`,
`epochMismatch(expected:current:)`, `alreadyUsed`, `envelopeMalformed`,
`envelopeMismatch`, `confirmationFailed`, `keyReused`, `core(String)`); unknown
messages are `.core` and fatal for an E2EE call. Error text is metadata and
contains no key material.

`NXCallKeyMaterial` owns the only Swift copy of the 32-byte key: it is not
`CustomStringConvertible` (cannot leak via string interpolation), `deinit`
zeroizes it, `zeroize()` is explicit for the happy path. `withRawKeyBytes`
hands the raw 32 bytes to the iOS `KeyProvider`; `base64URLKeyString` is only
the Android transport encoding of the same bytes (a Swift `String` cannot be
zeroized — hand it over and drop it). `CryptoBridge.zeroize(&data)` wipes a
mutable `Data` copy after the SDK took it.

The C ABI itself was already complete (`nexus_export_call_key`,
`nexus_call_key_envelope`, `nexus_accept_call_key_envelope`,
`nexus_retire_call_key`, `nexus_secure_buf_free`); this task added **no new C
symbols**, and the synced header copies stay byte-identical
(`crates/nexus-crypto/include/nexus_crypto.h` ==
`Sources/NexusCryptoBridge/nexus_crypto.h`).

The provider contract is also expressed as a protocol so the call layer can be
wired against an interface instead of the concrete bridge:

```swift
protocol NXCallKeyProviding: AnyObject {   // mock only for tests; never shipped
    func exportCallKeyMaterial(groupId: String, callId: String,
                               expectedEpoch: UInt64?) throws -> NXCallKeyMaterial
    func callKeyEnvelope(groupId: String, callId: String,
                         expectedEpoch: UInt64?) throws -> Data
    func acceptCallKeyEnvelope(groupId: String, callId: String,
                               envelope: Data) throws -> NXCallKeyMaterial
    func retireCallKey(callId: String) throws
}
extension CryptoBridge: NXCallKeyProviding {}
```

## 7. Mobile integration contract

The Rust core **and** the shared Swift bridge (`CryptoBridge`) are ready. The
remaining work is in the call layers, which are outside this task's write scope:
iOS `CallService`/`MLSChat`/`LiveKitClient` + the provider closure in
`NexusApp.swift`, and the Android Kotlin LiveKit bridge. The points below are
exact and ordered.

### 7.1 iOS (LiveKit Swift SDK, pinned in `ios/project.yml`)

Current state: `NXLiveKitNativeClient.connect(url:token:videoEnabled:e2eeKey:
Data?)` already builds `BaseKeyProvider(isSharedKey: true)`, calls
`provider.setKey(keyData:)`, passes
`RoomOptions(encryptionOptions: EncryptionOptions(keyProvider: provider))` and
only sets `isE2EEActive` after `RoomDelegate.didUpdateE2EEState == .ok`
(`ios/Nexus/Features/Calls/LiveKitClient.swift`). `NXCallService` already fails
closed when the provider returns nil/empty
(`ios/Nexus/Features/Calls/CallService.swift`). What is missing:

1. **Key provider hook**: `CallService` takes
   `NXCallE2EEKeyProvider = @MainActor (APICall) -> Data?` (default `{ _ in
   nil }`) and the composition root (`NexusApp.swift`, two `attach` call sites)
   passes `crypto.exportCallKey(groupId:callId:)` — the raw 32 bytes. That is
   the **correct material for the iOS SDK** (`BaseKeyProvider.setKey(keyData:)`
   stores them as provided), so the encoding needs no change; only the epoch
   binding/rotation/retire hooks are missing. Keep it fail-closed: the call
   service must abort with a visible E2EE error when the closure returns nil,
   never connect unencrypted. (The provider type itself should eventually become
   a throwing `NXCallKeyProviding` so the epoch and the error class are visible;
   the `Data?` signature is a compatibility layer.)
2. **CryptoBridge methods — DONE in this task** (§6.6):
   `exportCallKeyMaterial(groupId:callId:expectedEpoch:) throws`,
   `callKeyEnvelope(...) throws -> Data`,
   `acceptCallKeyEnvelope(...) throws -> NXCallKeyMaterial`,
   `retireCallKey(callId:) throws`, plus `parseCallKeyEnvelope`/`isCallKeyEnvelope`
   and the Android transport helpers
   `exportCallKeyBase64URL`/`acceptCallKeyEnvelopeBase64URL`.
   All FFI buffers are released with `nexus_secure_buf_free`; the key material
   object zeroizes on deinit; unknown core errors map to `NXCallKeyError.core`.
3. **Envelope delivery/filtering** (`ios/Nexus/Core/MLSChat.swift`): after
   `crypto.process` returns an application plaintext, call
   `CryptoBridge.isCallKeyEnvelope(processed.1)` **before** the JSON/UTF-8 chat
   branch; if true, parse it with `parseCallKeyEnvelope` to get `callId`/`epoch`,
   hand the bytes to the active `CallService`, and do **not** append it to
   `messages`/history (it must also never be rendered, stored or logged). On
   call start/rotation send the envelope with
   `CryptoBridge.callKeyEnvelope(...)` through the existing
   `type: "mls_application"` path (`api.sendEnvelope` uses the same MLS
   ciphertext as chat).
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

Pinned SDK: `ios/project.yml` exactly `2.21.0`
(`github.com/livekit/client-sdk-swift`). The adapter already uses the
non-deprecated `EncryptionOptions`; 2.21.0's `BaseKeyProvider` has both
`setKey(key:participantId:index:)` (UTF-8 of the string) and
`setKey(keyData:participantId:index:)` (bytes stored as provided). Options
default to PBKDF2, salt `"LKFrameEncryptionKey"`, key ring 16,
`ratchetWindowSize = 0`, AES-128. Both platforms feed the SDK the same **raw
32-byte** key; only the Swift→Kotlin transport is base64url. Keep these defaults
so iOS and Android agree (§7.2/§7.3).

### 7.2 Android (pinned LiveKit Android SDK 2.32.0)

Current state: the Android call layer does not derive keys itself — the shared
Swift `CryptoBridge` is the only MLS client on both platforms. The Kotlin media
bridge needs the key handed to it; whatever Kotlin code is added must follow this
contract (task-12 owns the Kotlin bridge; files under `Android/**` are outside
this task's write scope):

1. **Key transport Swift → Kotlin**: `AndroidLiveKit.launchCall(...)` gains
   `callID: String` and `e2eeKeyBase64URL: String`; the Swift call layer builds
   the latter with
   `CryptoBridge.exportCallKeyBase64URL(groupId:callId:)` = base64url without
   padding of the raw 32-byte key. `LiveKitBridge.launchCall` validates the call
   id (`1..=128` UTF-8 bytes, same bound as Rust), decodes the string and
   requires exactly 32 bytes, then passes it to `LiveKitCallSession.Config` as a
   ByteArray (or Intent extra for the Activity). Missing/blank/undecodable key =
   fail closed: post `error` + `ended(reason=e2ee_key_missing)` and **do not
   create a room**. Base64url is only transport: strings cross
   `AnyDynamicObject`/Intent extras safely, arbitrary binary does not.
2. **Provider options must match iOS 2.21.0**: both SDKs default to PBKDF2,
   salt `"LKFrameEncryptionKey"`, magic `"LK-ROCKS"`, `keyRingSize = 16`,
   `failureTolerance = -1`, GCM, AES-128. The one *different* default is the
   ratchet window: iOS 2.21.0 uses `0` ("disable automatic ratcheting for the
   default shared key mode"), Android 2.32.0 defaults to `16`. The Android
   provider must be built with explicit matching options:
   `BaseKeyProvider(ratchetSalt = "LKFrameEncryptionKey", uncryptedMagicBytes =
   "LK-ROCKS", ratchetWindowSize = 0, enableSharedKey = true, failureTolerance =
   -1, keyRingSize = 16, discardFrameWhenCryptorNotReady = false,
   keyDerivationAlgorithm = PBKDF2, keySize = KeyProviderKeySize.BITS_128)`.
3. **Install the raw 32 bytes** (the stock string API is unusable for binary
   key material): `BaseKeyProvider.setSharedKey(key: String, keyIndex)` calls
   `key.toByteArray()` (UTF-8) on 2.32.0, so a base64url/serialized string would
   put ~43 bytes of ASCII into the frame cryptor instead of the 32 key bytes.
   `BaseKeyProvider.rtcKeyProvider` is public in 2.32.0, so the bridge decodes
   the transport string and installs the raw bytes directly:
   ```kotlin
   val rawKey: ByteArray = base64URLDecode(config.e2eeKeyBase64URL) // strict, must be 32 bytes
   val keyProvider = BaseKeyProvider(/* options from step 2 */)
   val installed = try {
       keyProvider.rtcKeyProvider.setSharedKey(0, rawKey)
   } finally {
       rawKey.fill(0) // wipe our copy; the SDK keeps its own
   }
   if (!installed) return failClosed("E2EE: KeyProvider отверг ключ")
   ```
   This mirrors iOS `BaseKeyProvider.setKey(keyData:)`, which stores the provided
   bytes as-is: both SDKs then run their identical PBKDF2/salt/GCM derivation
   over the same 32 bytes and derive the same AES key.
4. **Room creation and key order**: E2EE options must exist on the room and the
   key must be installed before `connect` (a frame published before the key is
   set cannot be decrypted by the peer). Verified against the 2.32.0 source:
   `io.livekit.android.RoomOptions` has `e2eeOptions: E2EEOptions?`:
   ```kotlin
   val roomOptions = RoomOptions(e2eeOptions = E2EEOptions(keyProvider = keyProvider))
   val room = LiveKit.create(context, options = roomOptions)
   room.connect(url, token, ConnectOptions(autoSubscribe = true, audio = false, video = false))
   ```
   Expose `E2EEState` to the Swift layer as an event (only `OK` may flip the UI
   to "E2EE"); `MISSING_KEY`/`ENCRYPTION_FAILED`/`DECRYPTION_FAILED` are fatal
   for the call — never "retry without E2EE". Key-set ≠ E2EE working.
5. **Rotation/reconnect**: on an MLS epoch change while the call is live the
   Swift side derives the new key, verifies the envelope, then calls a new
   `AndroidLiveKit.setE2EEKey(base64URL)` bridge method which runs
   `keyProvider.rtcKeyProvider.setSharedKey(0, newRawBytes)` on the live session.
   v1 uses `keyIndex = 0` and overwrites (§7.3); a short media gap during
   rotation is expected and must not trigger an unencrypted fallback.
6. **No secrets in Logcat**: never log the Intent extra, the transport string or
   the `ByteArray`; hide/redact the key field in any `Config.toString()` (a
   Kotlin `data class` prints its properties). Error events may carry the
   `NXCallKeyError` class/name only.
7. **Envelope routing**: the shared Swift `MLSChat` (the same file is compiled on
   Android) filters `NXEK` plaintexts once step 3 of §7.1 is wired there; the
   Kotlin call screen needs the verified key handoff from that shared Swift call
   layer (`setE2EEKey`/`failClosed` above are that boundary).

Blocked/remaining for Android: the Kotlin changes and the
`Sources/NexusAndroid/AndroidLiveKit.swift` launch signature (it must pass
`callID` + `e2eeKeyBase64URL`; the old 6-argument `launchCall` call would fail at
runtime against the new Kotlin signature) are outside this task's write scope and
belong to task-12. Until they land, Android calls are DTLS-SRTP only and no
cross-platform E2EE claim can be made.

### 7.3 LiveKit `KeyProvider` semantics (shared-key mode)

- **Shared vs per-participant**: the design uses shared-key mode
  (`BaseKeyProvider(isSharedKey: true)` on iOS; shared-key install through
  `provider.rtcKeyProvider.setSharedKey` on Android). All room participants
  receive the same E2EE key. That is correct **only** if the room contains
  exactly the two call devices. The backend already scopes the room to a call in
  a direct chat and mints tokens per device for the two participants; the client
  must additionally abort if an unexpected participant ever appears (defence in
  depth) rather than letting it decrypt.
- **Include/exclude participant behaviour**: with a shared key there is no
  per-participant inclusion/exclusion; every publisher/subscriber in the room
  is included. Therefore: (a) never reuse a call id/room for a different call;
  (b) never add observers/recorders; (c) the removed-device case is solved by
  MLS epoch rotation (the removed device cannot derive the new key) and by
  removing it from the room, not by a LiveKit key-exclusion API; (d) if a
  participant joins before the key is set, its frames will not decrypt — the
  client must set the key before connect and treat `missing_key`/decrypt
  failures as fatal for the call, never as "retry without E2EE".
- **Key index / rotation (v1 rule: index 0)**: both platforms install the key
  at index `0` and, on rotation, overwrite index `0` with the new-epoch key.
  iOS's `BaseKeyProvider.setKey(keyData:)` in shared-key mode sets the current
  index itself; Android installs through
  `provider.rtcKeyProvider.setSharedKey(0, rawBytes)` (the public low-level
  provider, §7.2) because the stock `setSharedKey(String)` cannot carry binary
  material and 2.32.0 exposes no public "current key index" switch. Overwriting
  index 0 is deterministic on both SDKs, and the rotation window is an accepted
  short media gap (frames are lost, never leaked). Do **not** mix indices: if a
  future SDK upgrade enables a verified per-epoch index on both platforms, the
  key index becomes `epoch % 16` and old indices may stay in the ring for
  in-flight frames — never re-add a retired key.
- **Key size**: v1 uses the SDK default AES-128 on both platforms (PBKDF2 is
  applied to the raw key material; the key size is a frame-cryptor option, not
  the 32-byte MLS key length). A 128-bit peer and a 256-bit peer cannot decrypt
  each other. If 256-bit is required, set it explicitly and simultaneously on
  both: iOS `KeyProviderOptions(sharedKey: true, ..., keySize: .bits256)` +
  `BaseKeyProvider(options:)`, Android `BaseKeyProvider(ratchetWindowSize = 0,
  keySize = KeyProviderKeySize.BITS_256)`. Never ship one side changed.
- **Cross-platform material summary**: the SDK material is the **raw 32-byte
  MLS call key** on both platforms — iOS
  `BaseKeyProvider.setKey(keyData: rawKey)` stores it as provided; Android
  decodes the Swift→Kotlin base64url transport string back to those same 32
  bytes and calls `provider.rtcKeyProvider.setSharedKey(0, rawBytes)`. Never
  call Android's stock `BaseKeyProvider.setSharedKey(String)` with key material:
  it UTF-8s the string (~43 bytes for base64url), which is a different PBKDF2
  input than iOS and silently breaks interop. The base64url string is transport
  only (it may appear in Swift/Java memory but must never be logged/stored).
- **E2EE confirmation**: expose "encryption active" (`E2EEState.ok` /
  `E2eeManager` equivalent) to the call state machine. Key-set ≠ E2EE working.

## 8. What is proven, what is untested, what blocks it

### 8.1 Proven by `cargo test -p nexus-crypto` (this branch)

Full suite: **77 tests, 0 failed** (9 unit tests in `src/call.rs`, 19
integration tests in `tests/call_keys.rs`, 49 other crate tests). The CI variant
runs `cargo test -p nexus-crypto --features test-faults --all-targets`:
**79 tests, 0 failed** (the fault-injection feature adds two persistence tests).
Both commands pass on this Windows checkout; `cargo clippy -p nexus-crypto
--all-targets -- -D warnings` is also clean for the changed files.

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
| `member_of_another_mls_group_cannot_derive_call_key` | member of *another* chat group has no exporter for this group → no key |
| `forked_roster_at_the_same_epoch_is_rejected` | same epoch number, different member set → roster digest mismatch, envelope refused |
| `removed_device_cannot_derive_current_epoch_key` | removed device loses access after the removal commit; new key differs |
| `call_without_a_peer_is_rejected` | no peer / invalid ids fail before any MLS work |
| `envelope_round_trips_over_mls_application_message` | envelope delivered as MLS ciphertext, accepted by the peer, both directions |
| `tampered_and_malformed_envelopes_are_rejected` | bit-flip, truncation, trailing data and wrong-group envelope refused |
| `retired_call_key_cannot_be_reused` | call end retires the key; export/accept fail afterwards; new call works |
| `retire_before_derivation_fails_closed` | a call retired before its first derivation (fast reject/cancel) can never derive/accept later |
| `key_survives_app_restart_and_reconnect_rederives_it` | restart from encrypted state re-derives the same key; reconnect envelope verifies |
| `call_key_never_reaches_logs_state_or_backend_metadata` | raw/hex/base64url key absent from `Debug` logs, the encrypted MLS state file, the MLS wire ciphertext, error strings and a backend call/signalling record (incl. LiveKit token/url) |
| `ffi_flow::ffi_call_key_sequence` | the complete C-ABI sequence two hosts run: add member, export, envelope over `nexus_encrypt`/`nexus_process`, accept, stale epoch fails, retire fails closed |
| `ffi_flow::ffi_negative_paths_fail_closed` | ABI negatives: non-member, null handle, tampered envelope (wrong key), envelope to an outsider, retire-before-derive; no key is ever written to an output buffer on error |
| `call::tests::context_and_confirmation_match_frozen_cross_platform_vectors` | the exporter context encoding and confirmation tag are frozen byte-for-byte (hex KAT) — a cross-platform/version-skew regression fails this test |
| `call::tests::registry_retire_before_any_derivation_blocks_later_use` | the lifecycle registry tombstones a call id even when no key was derived |

The negatives required by the call-E2EE goal are all covered: **wrong key**
(tampered envelope/AES-GCM frame), **non-participant** (outsider + member of a
different MLS group), **stale epoch** (old expected epoch + old envelope),
**removed device** (no exporter for the new epoch), and **no key in
logs/DB/signalling** (scan of `Debug`, state file, wire ciphertext, error
strings and a simulated backend record).

Security properties argued in §2 and enforced by the tests: domain separation
(label + context), call/group/epoch/roster binding, membership authorization,
forward secrecy on removal/rotation, fail-closed validation, memory lifetime
(redacted `Debug`, zeroize-on-drop, secure buffer free).

### 8.2 Not tested here (needs devices/credentials/CI runners)

- Real LiveKit SDK E2EE: iOS (Swift) and Android (Kotlin) `KeyProvider`
  accepting the key, frame cryptor encrypt/decrypt, iPhone↔Android interop, key
  rotation during live media, reconnection, data-channel encryption.
- SDK interop of the decided KeyProvider contract (**raw 32-byte** SDK material,
  base64url only as the Swift→Kotlin transport, `ratchetWindowSize = 0`,
  AES-128 default, key index 0) — the source-level contract is pinned and
  documented in §7.2/§7.3, but only a two-device call proves the two SDK builds
  derive the same AES key.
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

1. **Mobile call-layer wiring is not implemented** (the Rust core and the shared
   Swift `CryptoBridge` are done). iOS still lacks: the `NXEK` filter + envelope
   sending in `MLSChat`, the envelope handshake/`expectedEpoch` handling and
   rotation/retire hooks in `CallService`, and the epoch-aware provider on the
   existing raw-bytes closure in `NexusApp`. Android still lacks the whole
   Kotlin E2EE path (§7.2, task-12 owns it). This is the gating blocker.
2. **Cross-platform KeyProvider interop must be proven on devices.** The
   contract is decided and source-verified (§7.2), but only a real
   iPhone↔Android call proves that the two SDK builds (iOS 2.21.0 / Android
   2.32.0) run the same frame-cryptor KDF over the same raw 32-byte material. If
   they do not interoperate, the fallback is a custom `KeyProvider` on both
   platforms (allowed by LiveKit for MLS/rotation) fed from the same Rust API.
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

- [x] iOS: `CryptoBridge` exposes the four FFI calls (epoch-pinned), secure-frees
      buffers, zeroizes key material, and exposes `NXEK` envelope
      detection/routing helpers + the fail-closed `NXCallKeyProviding` contract.
- [x] Rust: retire-before-derivation tombstone; frozen cross-platform
      context/confirmation vectors; no-key-in-logs/state/wire/metadata test.
- [ ] iOS: `NXCallE2EEKeyProvider` (or its throwing replacement) returns the raw
      MLS key and aborts with `NXCallKeyError` on derivation failure;
      `CallService` ends the call on error.
- [ ] iOS: `MLSChat` filters `NXEK` from history and sends envelopes over
      `mls_application`; `CallService` runs the envelope handshake and only then
      flips `isE2EE`/UI.
- [ ] Android: Kotlin bridge builds the room with
      `RoomOptions(e2eeOptions = …)` + matching `BaseKeyProvider` options,
      decodes the base64url transport to raw 32 bytes and installs them via
      `rtcKeyProvider.setSharedKey(0, bytes)` before connect; exposes E2EE state
      and never logs the key (§7.2).
- [ ] Envelope is filtered out of chat history on both platforms.
- [ ] Key handshake verified before media: both sides reach the same epoch and
      `accept_call_key_envelope` succeeds before `isE2EEActive`/UI flips to
      "E2EE".
- [ ] Two-device (iOS↔iOS, iOS↔Android) audio and video call with LiveKit E2EE
      active; SFU-side capture shows undecryptable frames; logs grepped for key
      material (none).
- [ ] Rotation test: add a device to the chat MLS group mid-call → both sides
      rotate (index 0 overwrite, media gap allowed) and recover; removed device
      loses new-epoch media.
- [ ] Reconnect test: airplane mode/relaunch mid-call → key re-derived,
      handshake re-run, media recovers, no plaintext window.
- [ ] Call end retires the key (also for calls that never derived one); the same
      call id cannot be reused.
- [ ] UI copy changed everywhere only after all of the above; SECURITY.md §3 and
      ARCHITECTURE.md §10 updated at the same time.

## 9. Files, references, change list

Changed in this task (uncommitted, branch `release-alpha` @ `0af5c0c`; only the
three scoped paths are touched):

| Path | Change |
|---|---|
| `crates/nexus-crypto/src/call.rs` | lifecycle registry: `retired_calls` tombstone so a call retired before its first derivation can never get a key; zeroize decoded key/tag on malformed-envelope error paths; zeroize the confirmation scratch copy; two new unit tests (retire tombstone, frozen context/confirmation KAT) |
| `crates/nexus-crypto/tests/call_keys.rs` | 5 new tests (19 total): other-group non-participant, forked roster at equal epoch, retire-before-derivation, no-key-in-logs/state/wire/backend-metadata, ABI negative paths |
| `ios/Nexus/Crypto/CryptoBridge.swift` | full call-key ABI surface: epoch-pinned derive/build/verify, retire, `NXCallKeyError` classification, zeroizing `NXCallKeyMaterial` with raw 32-byte accessors, base64url Android transport helpers (string only between Swift and Kotlin; the SDKs get raw bytes), `NXEK` envelope parser for the MLS application path, `NXCallKeyProviding` fail-closed protocol |
| `docs/calls/E2EE.md` | this document: status, §6.6 iOS bridge surface, §7.1–7.3 exact remaining wiring + cross-platform encoding, §8 proof/blockers/checklist, this list |

No C ABI/header change was needed: the four call-key symbols and
`nexus_secure_buf_free` already exist and the synced header copies are
byte-identical. No Android bridge, no iOS call UI/`CallService`/`NexusApp` edit is
part of this task; those are listed as remaining integration steps in §7.

References:

- RFC 9420 (MLS), §11 Exporter; OpenMLS 0.9 `MlsGroup::export_secret`.
- [LiveKit E2EE get-started](https://docs.livekit.io/transport/encryption/start/),
  [custom key providers](https://docs.livekit.io/transport/encryption/start/#custom-key-provider)
  (rotation/MLS explicitly supported via a custom key provider).
- Pinned iOS SDK source (2.21.0):
  [`BaseKeyProvider`/`KeyProviderOptions`](https://github.com/livekit/client-sdk-swift/blob/2.21.0/Sources/LiveKit/E2EE/KeyProvider.swift)
  — PBKDF2 default, `ratchetWindowSize = 0`, `setKey(keyData:)` stores raw bytes,
  `setKey(key:)` is UTF-8 of the string, `setCurrentKeyIndex` exists.
- Pinned Android SDK source (2.32.0):
  [`BaseKeyProvider`/`KeyProviderKeySize`](https://github.com/livekit/client-sdk-android/blob/v2.32.0/livekit-android-sdk/src/main/java/io/livekit/android/e2ee/KeyProvider.kt)
  — public `rtcKeyProvider`, `setSharedKey(key: String)` calls
  `key.toByteArray()` (UTF-8), `rtcKeyProvider.setSharedKey(index, ByteArray)` is
  the raw-bytes path; [`E2EEOptions`/defaults](https://github.com/livekit/client-sdk-android/blob/v2.32.0/livekit-android-sdk/src/main/java/io/livekit/android/e2ee/E2EEOptions.kt)
  — PBKDF2, `ratchetWindowSize = 16`, `keyRingSize = 16`, AES-128 default; and
  [`io.livekit.android.RoomOptions`](https://github.com/livekit/client-sdk-android/blob/v2.32.0/livekit-android-sdk/src/main/java/io/livekit/android/RoomOptions.kt)
  — the E2EE field is `e2eeOptions: E2EEOptions?`.
- [ADR-0005 MLS](../adr/0005-mls.md), [SECURITY.md](SECURITY.md) (current media
  plane), [ARCHITECTURE.md](ARCHITECTURE.md) (call signalling/state machine),
  `ios/CALLS.md` (current "no E2EE" product statement).
