//! Per-call end-to-end media keys derived from the MLS exporter.
//!
//! The MLS epoch exporter is a deterministic function of the epoch secret, the
//! caller supplied `label` and `context`. Every member of the group at epoch
//! `E` derives the same exporter output for the same `(label, context)`, and
//! nobody else can: a device that is not in the group at epoch `E` has neither
//! the epoch secret nor the ciphertext of the group's application messages.
//!
//! A NEXUS call therefore does not need the backend (nor LiveKit, nor a push
//! payload) to transport a media key. It derives one:
//!
//! ```text
//! call_key = MLS-Exporter(epoch_secret_E,
//!                         label   = "nexus-call-key-v1",
//!                         context = "nexus-call-key-context-v1"
//!                                   || group_id || call_id || epoch_E
//!                                   || roster_digest_E,
//!                         length  = 32)
//! ```
//!
//! * `label` is the domain separation of this protocol use of the exporter
//!   (MLS 9420 §8/RFC 9420 §11 "Exporter"). It can never collide with another
//!   use of `export_secret` in this or another version of the app.
//! * `context` binds the key to the call (`call_id`), to the MLS group
//!   (`group_id`) and to the exact group state (`epoch` + `roster_digest`), so
//!   a key derived for one call/group/epoch can never be valid for another.
//! * The exporter secret is forward secret and changes with every commit, so a
//!   device that is removed (or a device that has not received the current
//!   epoch yet) cannot derive the current call key.
//!
//! The key bytes never leave the device on the wire in a form the server can
//! read: `CallKeyEnvelope` (a versioned, self-describing control message) is
//! delivered inside a regular MLS application message, i.e. inside the same
//! MLS ciphertext the chat already uses. The receiving device still derives
//! the key locally and only accepts the envelope if every field matches its own
//! state byte for byte (see [`Client::accept_call_key_envelope`]).
//!
//! This module is intentionally memory-only. Derived keys are never written to
//! the persistent MLS state file; after a restart the device re-derives them
//! from the (persisted) MLS epoch, which only works while it is still a member
//! of the same epoch. A removed device stays removed.

use std::collections::{HashMap, HashSet};

use hkdf::Hkdf;
use openmls::prelude::MlsGroup;
use openmls_rust_crypto::OpenMlsRustCrypto;
use openmls_traits::OpenMlsProvider;
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, Zeroizing};

use crate::{Client, Error};

/// Exporter label: the domain separation string. This is the ONLY use of the
/// MLS exporter for media keys; changing it is a key-schedule break and must
/// bump [`ENVELOPE_VERSION`] as well.
pub const CALL_KEY_LABEL: &str = "nexus-call-key-v1";

/// LiveKit / WebRTC frame cryptor key length. 32 bytes (AES-256-GCM key).
pub const CALL_KEY_LEN: usize = 32;

/// Bounds on opaque identifiers. `call_id` is a server ULID today, but this
/// layer treats it as opaque bytes; the bound is a denial-of-service guard.
pub const MAX_CALL_ID_LEN: usize = 128;
pub const MAX_GROUP_ID_LEN: usize = 1024;

/// Wire version of [`CallKeyEnvelope`]. Format is append-only per version.
pub const ENVELOPE_VERSION: u8 = 1;

const ENVELOPE_MAGIC: [u8; 4] = *b"NXEK";
const ENVELOPE_KIND_CALL_KEY: u8 = 1;
const CONTEXT_DOMAIN: &[u8] = b"nexus-call-key-context-v1";
const CONFIRM_DOMAIN: &[u8] = b"nexus-call-key-confirm-v1";
const ENVELOPE_FIXED_LEN: usize = 4 + 1 + 1 + 8 + 2 + 2 + 32 + 32 + 32;
const MAX_ENVELOPE_LEN: usize = 4096;

/// A 32-byte per-call media key plus the MLS state it is bound to.
///
/// The key is zeroized on drop and never appears in `Debug` output. There is
/// deliberately no `Clone`: a second copy is a second place to leak it from.
pub struct CallKey {
    key: [u8; CALL_KEY_LEN],
    group_id: Vec<u8>,
    call_id: Vec<u8>,
    epoch: u64,
    roster_digest: [u8; 32],
}

impl CallKey {
    fn new(
        key: [u8; CALL_KEY_LEN],
        group_id: &[u8],
        call_id: &[u8],
        epoch: u64,
        roster_digest: [u8; 32],
    ) -> Self {
        Self {
            key,
            group_id: group_id.to_vec(),
            call_id: call_id.to_vec(),
            epoch,
            roster_digest,
        }
    }

    /// Raw 32-byte key for the platform frame cryptor / LiveKit KeyProvider.
    /// Callers must not log, persist or transmit it outside the E2EE channel.
    pub fn key_bytes(&self) -> &[u8; CALL_KEY_LEN] {
        &self.key
    }

    /// MLS epoch the key was derived from. A newer epoch means a new key.
    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    /// Opaque call identifier the key is bound to.
    pub fn call_id(&self) -> &[u8] {
        &self.call_id
    }

    /// MLS group the key was derived from (the direct-chat group for 1:1 calls).
    pub fn group_id(&self) -> &[u8] {
        &self.group_id
    }

    /// SHA-256 over the sorted member signature keys at the derivation epoch.
    pub fn roster_digest(&self) -> [u8; 32] {
        self.roster_digest
    }
}

impl std::fmt::Debug for CallKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CallKey")
            .field("epoch", &self.epoch)
            .field("call_id_len", &self.call_id.len())
            .field("group_id_len", &self.group_id.len())
            .field("key", &"<redacted>")
            .finish()
    }
}

impl Drop for CallKey {
    fn drop(&mut self) {
        self.key.zeroize();
    }
}

/// MLS state a call key is derived from, before it is wrapped in [`CallKey`].
struct Derived {
    key: [u8; CALL_KEY_LEN],
    epoch: u64,
    roster_digest: [u8; 32],
}

impl Drop for Derived {
    fn drop(&mut self) {
        self.key.zeroize();
    }
}

/// A versioned call-key confirmation envelope.
///
/// It is sent as the plaintext of an MLS application message (so the server
/// only sees MLS ciphertext). It contains the derived key and a confirmation
/// tag so the receiving device can prove byte equality, but the receiver must
/// always derive locally and compare; the envelope key is never authoritative.
struct Envelope {
    group_id: Vec<u8>,
    call_id: Vec<u8>,
    epoch: u64,
    roster_digest: [u8; 32],
    key: [u8; CALL_KEY_LEN],
    confirmation: [u8; 32],
}

impl Drop for Envelope {
    fn drop(&mut self) {
        self.key.zeroize();
        self.confirmation.zeroize();
    }
}

/// In-memory, per-process bookkeeping that enforces the call-key lifecycle.
///
/// It is deliberately not persisted: after a restart the client re-derives the
/// key from MLS state (which is the source of truth). The registry only guards
/// the current process against protocol mistakes:
///
/// * a retired call (`retire_call_key`) can never export or accept a key again;
/// * a key derived for a different epoch of the same call is retired when the
///   new epoch is first exported, so both sides rotate in lockstep;
/// * the same 32-byte key must never be recorded for two different
///   `(group_id, call_id, epoch)` triples (context-encoding regression guard).
#[derive(Default)]
pub(crate) struct CallKeyRegistry {
    /// Keyed by `(group_id, call_id)`: a call is scoped to one MLS group.
    calls: HashMap<(Vec<u8>, Vec<u8>), CallState>,
    fingerprints: HashMap<[u8; 32], (Vec<u8>, Vec<u8>, u64)>,
    /// Calls retired before any key was ever derived. The call lifecycle allows
    /// a host to retire a call *before* the first derivation (fast reject,
    /// cancel, timeout, signalling failure). Without this tombstone such a call
    /// would leave no state in [`Self::calls`] and a later export would be
    /// allowed: a terminal call could then get an E2EE key. Keep the tombstone
    /// for the process lifetime (keys are per process anyway).
    retired_calls: HashSet<Vec<u8>>,
}

struct CallState {
    current_epoch: u64,
    retired_epochs: Vec<u64>,
    retired: bool,
}

impl CallKeyRegistry {
    fn state_key(group_id: &[u8], call_id: &[u8]) -> (Vec<u8>, Vec<u8>) {
        (group_id.to_vec(), call_id.to_vec())
    }

    /// Fails when this call's key has already been used (call ended/retired).
    fn ensure_usable(&self, call_id: &[u8], group_id: &[u8]) -> Result<(), Error> {
        if self.retired_calls.contains(call_id) {
            return Err(Error::CallKeyAlreadyUsed);
        }
        if self
            .calls
            .get(&Self::state_key(group_id, call_id))
            .map(|state| state.retired)
            .unwrap_or(false)
        {
            return Err(Error::CallKeyAlreadyUsed);
        }
        Ok(())
    }

    fn is_retired_epoch(&self, call_id: &[u8], group_id: &[u8], epoch: u64) -> bool {
        self.calls
            .get(&Self::state_key(group_id, call_id))
            .map(|state| state.retired_epochs.contains(&epoch))
            .unwrap_or(false)
    }

    /// Records a successful derivation. `ensure_usable` must have passed.
    fn record(
        &mut self,
        call_id: &[u8],
        group_id: &[u8],
        epoch: u64,
        key: &[u8; CALL_KEY_LEN],
    ) -> Result<(), Error> {
        let mut fingerprint = [0u8; 32];
        fingerprint.copy_from_slice(&Sha256::digest(key));
        if let Some((other_call, other_group, other_epoch)) = self.fingerprints.get(&fingerprint) {
            if other_call != call_id || other_group != group_id || *other_epoch != epoch {
                // Practically impossible unless the context encoding regressed
                // or HKDF output repeated. Never let one media key serve two
                // calls.
                return Err(Error::CallKeyReused);
            }
        }
        self.fingerprints
            .insert(fingerprint, (call_id.to_vec(), group_id.to_vec(), epoch));

        match self.calls.get_mut(&Self::state_key(group_id, call_id)) {
            Some(state) => {
                if state.current_epoch < epoch {
                    state.retired_epochs.push(state.current_epoch);
                    state.current_epoch = epoch;
                }
            }
            None => {
                self.calls.insert(
                    Self::state_key(group_id, call_id),
                    CallState {
                        current_epoch: epoch,
                        retired_epochs: Vec::new(),
                        retired: false,
                    },
                );
            }
        }
        Ok(())
    }

    /// Marks every record for `call_id` as used. Later exports/accepts fail with
    /// [`Error::CallKeyAlreadyUsed`]. Idempotent. Works even when the call never
    /// had a key derived in this process (terminal state before setup).
    fn retire(&mut self, call_id: &[u8]) {
        self.retired_calls.insert(call_id.to_vec());
        for ((_group, call), state) in self.calls.iter_mut() {
            if call.as_slice() == call_id {
                state.retired = true;
            }
        }
    }
}

/// Bound-checked opaque identifiers shared by every entry point.
fn validate_ids(group_id: &[u8], call_id: &[u8]) -> Result<(), Error> {
    if group_id.is_empty() || group_id.len() > MAX_GROUP_ID_LEN {
        return Err(Error::CallKeyInvalidGroupId);
    }
    if call_id.is_empty() || call_id.len() > MAX_CALL_ID_LEN {
        return Err(Error::CallKeyInvalidCallId);
    }
    Ok(())
}

/// SHA-256 domain separator over the epoch roster. Only signature keys are
/// hashed (they are public) and they are sorted, so every member of the same
/// epoch computes the same digest regardless of its own leaf position.
fn roster_digest(group: &MlsGroup) -> [u8; 32] {
    let mut keys: Vec<Vec<u8>> = group
        .members()
        .map(|member| member.signature_key.clone())
        .collect();
    keys.sort();
    let mut hasher = Sha256::new();
    hasher.update(b"nexus-call-roster-v1");
    hasher.update((keys.len() as u32).to_be_bytes());
    for key in keys {
        hasher.update((key.len() as u32).to_be_bytes());
        hasher.update(key);
    }
    hasher.finalize().into()
}

fn write_len_prefixed(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(bytes);
}

/// The exporter context for a call key. Also used as the input to the
/// confirmation KDF, so the tag authenticates the exact same binding.
fn context_bytes(group_id: &[u8], call_id: &[u8], epoch: u64, roster_digest: &[u8; 32]) -> Vec<u8> {
    let mut context =
        Vec::with_capacity(CONTEXT_DOMAIN.len() + 8 + group_id.len() + call_id.len() + 32);
    context.extend_from_slice(CONTEXT_DOMAIN);
    write_len_prefixed(&mut context, group_id);
    write_len_prefixed(&mut context, call_id);
    context.extend_from_slice(&epoch.to_be_bytes());
    context.extend_from_slice(roster_digest);
    context
}

/// Deterministic key-confirmation tag. It is not a MAC against a group member
/// (any member can derive the key); its job is to prove that sender and
/// receiver ended up with the same key bound to the same call context, like the
/// MLS confirmation tag proves epoch agreement.
fn key_confirmation(
    key: &[u8; CALL_KEY_LEN],
    group_id: &[u8],
    call_id: &[u8],
    epoch: u64,
    roster_digest: &[u8; 32],
) -> [u8; 32] {
    let mut info = Vec::with_capacity(CONFIRM_DOMAIN.len() + 160);
    info.extend_from_slice(CONFIRM_DOMAIN);
    info.extend_from_slice(&context_bytes(group_id, call_id, epoch, roster_digest));
    let hkdf = Hkdf::<Sha256>::new(None, key);
    let mut out = [0u8; 32];
    hkdf.expand(&info, &mut out)
        .expect("32 bytes is a valid HKDF-SHA256 output length");
    out
}

/// Derives the per-call key from the group's current epoch exporter.
///
/// Fails unless the group is active (i.e. this device is a confirmed member of
/// the current epoch) and has a peer (a call has at least two participants).
fn derive_call_key(
    provider: &OpenMlsRustCrypto,
    group: &MlsGroup,
    group_id: &[u8],
    call_id: &[u8],
) -> Result<Derived, Error> {
    if !group.is_active() {
        // The device was removed, or it is in the middle of a commit it cannot
        // export from. Either way there is no confirmed epoch to key a call.
        return Err(Error::CallKeyInactiveGroup);
    }
    if group.members().count() < 2 {
        // "Export a per-call key after group membership is confirmed": a group
        // with only this device has no call peer yet.
        return Err(Error::CallKeyNoPeer);
    }
    let epoch = group.epoch().as_u64();
    let roster = roster_digest(group);
    let context = context_bytes(group_id, call_id, epoch, &roster);
    // OpenMLS returns the exporter output in a heap `Vec`; wrap it so the
    // allocation is wiped on every path (including the theoretically impossible
    // wrong-length case) instead of being freed with the key still in it.
    let raw = Zeroizing::new(
        group
            .export_secret(provider.crypto(), CALL_KEY_LABEL, &context, CALL_KEY_LEN)
            .map_err(|e| Error::Mls(format!("call key exporter: {e:?}")))?,
    );
    let key: [u8; CALL_KEY_LEN] = raw
        .as_slice()
        .try_into()
        .map_err(|_| Error::Mls("call key exporter returned the wrong length".into()))?;
    Ok(Derived {
        key,
        epoch,
        roster_digest: roster,
    })
}

fn push_u16(out: &mut Vec<u8>, value: usize) -> Result<(), Error> {
    let value = u16::try_from(value).map_err(|_| Error::CallKeyEnvelopeMalformed)?;
    out.extend_from_slice(&value.to_be_bytes());
    Ok(())
}

fn encode_envelope(derived: &Derived, group_id: &[u8], call_id: &[u8]) -> Result<Vec<u8>, Error> {
    let mut out = Vec::with_capacity(ENVELOPE_FIXED_LEN + group_id.len() + call_id.len());
    out.extend_from_slice(&ENVELOPE_MAGIC);
    out.push(ENVELOPE_VERSION);
    out.push(ENVELOPE_KIND_CALL_KEY);
    out.extend_from_slice(&derived.epoch.to_be_bytes());
    push_u16(&mut out, group_id.len())?;
    push_u16(&mut out, call_id.len())?;
    out.extend_from_slice(group_id);
    out.extend_from_slice(call_id);
    out.extend_from_slice(&derived.roster_digest);
    out.extend_from_slice(&derived.key);
    // Only after every fallible step: derive the tag, append it, then wipe the
    // local copy (the envelope is the only owner from here on).
    let mut confirmation = key_confirmation(
        &derived.key,
        group_id,
        call_id,
        derived.epoch,
        &derived.roster_digest,
    );
    out.extend_from_slice(&confirmation);
    confirmation.zeroize();
    Ok(out)
}

fn take<'a>(bytes: &'a [u8], pos: &mut usize, len: usize) -> Result<&'a [u8], Error> {
    let end = pos
        .checked_add(len)
        .ok_or(Error::CallKeyEnvelopeMalformed)?;
    if end > bytes.len() {
        return Err(Error::CallKeyEnvelopeMalformed);
    }
    let slice = &bytes[*pos..end];
    *pos = end;
    Ok(slice)
}

fn decode_envelope(bytes: &[u8]) -> Result<Envelope, Error> {
    if bytes.len() < ENVELOPE_FIXED_LEN || bytes.len() > MAX_ENVELOPE_LEN {
        return Err(Error::CallKeyEnvelopeMalformed);
    }
    let mut pos = 0usize;
    if take(bytes, &mut pos, 4)? != ENVELOPE_MAGIC {
        return Err(Error::CallKeyEnvelopeMalformed);
    }
    let version = take(bytes, &mut pos, 1)?[0];
    if version != ENVELOPE_VERSION {
        return Err(Error::CallKeyEnvelopeMalformed);
    }
    let kind = take(bytes, &mut pos, 1)?[0];
    if kind != ENVELOPE_KIND_CALL_KEY {
        return Err(Error::CallKeyEnvelopeMalformed);
    }
    let epoch = u64::from_be_bytes(
        take(bytes, &mut pos, 8)?
            .try_into()
            .map_err(|_| Error::CallKeyEnvelopeMalformed)?,
    );
    let group_len = u16::from_be_bytes(
        take(bytes, &mut pos, 2)?
            .try_into()
            .map_err(|_| Error::CallKeyEnvelopeMalformed)?,
    ) as usize;
    let call_len = u16::from_be_bytes(
        take(bytes, &mut pos, 2)?
            .try_into()
            .map_err(|_| Error::CallKeyEnvelopeMalformed)?,
    ) as usize;
    if group_len == 0 || group_len > MAX_GROUP_ID_LEN || call_len == 0 || call_len > MAX_CALL_ID_LEN
    {
        return Err(Error::CallKeyEnvelopeMalformed);
    }
    let group_id = take(bytes, &mut pos, group_len)?.to_vec();
    let call_id = take(bytes, &mut pos, call_len)?.to_vec();
    let mut roster_digest = [0u8; 32];
    roster_digest.copy_from_slice(take(bytes, &mut pos, 32)?);
    // From here on `key` and `confirmation` hold secret material. Every error
    // path below (including a malformed/trailing-byte envelope) must wipe them
    // before returning: a failed decode is attacker controlled, so leaving the
    // bytes on the stack/heap would be exactly what key hygiene forbids.
    let mut key = [0u8; CALL_KEY_LEN];
    let mut confirmation = [0u8; 32];
    let Ok(key_slice) = take(bytes, &mut pos, CALL_KEY_LEN) else {
        return Err(Error::CallKeyEnvelopeMalformed);
    };
    key.copy_from_slice(key_slice);
    let Ok(conf_slice) = take(bytes, &mut pos, 32) else {
        key.zeroize();
        return Err(Error::CallKeyEnvelopeMalformed);
    };
    confirmation.copy_from_slice(conf_slice);
    if pos != bytes.len() {
        // Trailing bytes: refuse rather than silently accept a newer/extended
        // format under the v1 version number.
        key.zeroize();
        confirmation.zeroize();
        return Err(Error::CallKeyEnvelopeMalformed);
    }
    Ok(Envelope {
        group_id,
        call_id,
        epoch,
        roster_digest,
        key,
        confirmation,
    })
}

/// Constant-time comparison for key/tag material.
fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

impl Client {
    /// Exports the per-call E2EE media key for `call_id` from the current MLS
    /// epoch of `group_id`.
    ///
    /// * `expected_epoch`: when `Some(e)`, the group must currently be at epoch
    ///   `e`, otherwise [`Error::CallKeyEpochMismatch`] is returned. This is how
    ///   a caller rejects an old (stale) key after membership/epoch changes.
    ///   `None` accepts the current epoch.
    ///
    /// Fails when the group is unknown ([`Error::UnknownGroup`]), this device has
    /// no confirmed peer yet ([`Error::CallKeyNoPeer`]), the device is removed
    /// ([`Error::CallKeyInactiveGroup`]) or the call's key was already retrieved
    /// and then retired/used ([`Error::CallKeyAlreadyUsed`]).
    pub fn export_call_key(
        &mut self,
        group_id: &[u8],
        call_id: &[u8],
        expected_epoch: Option<u64>,
    ) -> Result<CallKey, Error> {
        validate_ids(group_id, call_id)?;
        self.call_keys.ensure_usable(call_id, group_id)?;
        let group = self.take_group(group_id)?;
        let result = derive_call_key(&self.provider, &group, group_id, call_id);
        self.put_group(group_id, group);
        let derived = result?;
        if let Some(expected) = expected_epoch {
            if expected != derived.epoch {
                return Err(Error::CallKeyEpochMismatch {
                    envelope_epoch: expected,
                    current_epoch: derived.epoch,
                });
            }
        }
        if self
            .call_keys
            .is_retired_epoch(call_id, group_id, derived.epoch)
        {
            return Err(Error::CallKeyAlreadyUsed);
        }
        self.call_keys
            .record(call_id, group_id, derived.epoch, &derived.key)?;
        Ok(CallKey::new(
            derived.key,
            group_id,
            call_id,
            derived.epoch,
            derived.roster_digest,
        ))
    }

    /// Builds the `CallKeyEnvelope` v1 control message for `call_id`.
    ///
    /// The returned bytes must be delivered as the plaintext of an MLS
    /// application message (`encrypt` on the sender, `process` on the
    /// receiver). This performs the same derivation and epoch/usage validation
    /// as [`Client::export_call_key`].
    pub fn call_key_envelope(
        &mut self,
        group_id: &[u8],
        call_id: &[u8],
        expected_epoch: Option<u64>,
    ) -> Result<Vec<u8>, Error> {
        validate_ids(group_id, call_id)?;
        self.call_keys.ensure_usable(call_id, group_id)?;
        let group = self.take_group(group_id)?;
        let result = derive_call_key(&self.provider, &group, group_id, call_id);
        self.put_group(group_id, group);
        let derived = result?;
        if let Some(expected) = expected_epoch {
            if expected != derived.epoch {
                return Err(Error::CallKeyEpochMismatch {
                    envelope_epoch: expected,
                    current_epoch: derived.epoch,
                });
            }
        }
        if self
            .call_keys
            .is_retired_epoch(call_id, group_id, derived.epoch)
        {
            return Err(Error::CallKeyAlreadyUsed);
        }
        self.call_keys
            .record(call_id, group_id, derived.epoch, &derived.key)?;
        encode_envelope(&derived, group_id, call_id)
    }

    /// Verifies a `CallKeyEnvelope` v1 received as the plaintext of an MLS
    /// application message and returns the verified call key.
    ///
    /// Security invariants enforced here:
    ///
    /// * the envelope must be for the expected `call_id` and `group_id`
    ///   ([`Error::CallKeyEnvelopeMismatch`]);
    /// * its epoch and roster digest must equal this device's current MLS state
    ///   (no stale/replayed envelope, no forked group accepted);
    /// * the embedded key and confirmation tag must equal what this device
    ///   derives itself ([`Error::CallKeyEnvelopeConfirmation`]). The envelope's
    ///   key bytes are never adopted: a receiver that cannot derive the same key
    ///   must not start the call.
    /// * a retired/used call key is rejected ([`Error::CallKeyAlreadyUsed`]).
    ///
    /// The MLS layer authenticates *which* group member sent the application
    /// message; the platform should additionally check that sender identity is
    /// the expected call peer before enabling media (see docs/calls/E2EE.md).
    pub fn accept_call_key_envelope(
        &mut self,
        group_id: &[u8],
        call_id: &[u8],
        envelope: &[u8],
    ) -> Result<CallKey, Error> {
        validate_ids(group_id, call_id)?;
        let envelope = decode_envelope(envelope)?;
        if envelope.call_id != call_id || envelope.group_id != group_id {
            return Err(Error::CallKeyEnvelopeMismatch);
        }
        self.call_keys.ensure_usable(call_id, group_id)?;
        let group = self.take_group(group_id)?;
        let result = derive_call_key(&self.provider, &group, group_id, call_id);
        self.put_group(group_id, group);
        let derived = result?;
        if envelope.epoch != derived.epoch {
            return Err(Error::CallKeyEpochMismatch {
                envelope_epoch: envelope.epoch,
                current_epoch: derived.epoch,
            });
        }
        if envelope.roster_digest != derived.roster_digest {
            // Same epoch but a different member set: the two devices are on a
            // forked group state. Epoch agreement alone is not enough.
            return Err(Error::CallKeyEnvelopeMismatch);
        }
        let expected_confirmation = key_confirmation(
            &derived.key,
            group_id,
            call_id,
            derived.epoch,
            &derived.roster_digest,
        );
        if !ct_eq(&envelope.key, &derived.key)
            || !ct_eq(&envelope.confirmation, &expected_confirmation)
        {
            return Err(Error::CallKeyEnvelopeConfirmation);
        }
        if self
            .call_keys
            .is_retired_epoch(call_id, group_id, derived.epoch)
        {
            return Err(Error::CallKeyAlreadyUsed);
        }
        self.call_keys
            .record(call_id, group_id, derived.epoch, &derived.key)?;
        Ok(CallKey::new(
            derived.key,
            group_id,
            call_id,
            derived.epoch,
            derived.roster_digest,
        ))
    }

    /// Marks the call key as used. The host MUST call this when a call reaches a
    /// terminal state (hangup, reject, cancel, timeout, failed). Afterwards any
    /// further export/accept for that `call_id` fails with
    /// [`Error::CallKeyAlreadyUsed`]: one LiveKit E2EE key never outlives its
    /// call. Idempotent.
    pub fn retire_call_key(&mut self, call_id: &[u8]) -> Result<(), Error> {
        if call_id.is_empty() || call_id.len() > MAX_CALL_ID_LEN {
            return Err(Error::CallKeyInvalidCallId);
        }
        self.call_keys.retire(call_id);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn derived(epoch: u64) -> Derived {
        Derived {
            key: [7u8; CALL_KEY_LEN],
            epoch,
            roster_digest: [9u8; 32],
        }
    }

    #[test]
    fn envelope_round_trips() {
        let d = derived(3);
        let bytes = encode_envelope(&d, b"group-1", b"call-1").unwrap();
        let env = decode_envelope(&bytes).unwrap();
        assert_eq!(env.group_id, b"group-1");
        assert_eq!(env.call_id, b"call-1");
        assert_eq!(env.epoch, 3);
        assert_eq!(env.roster_digest, d.roster_digest);
        assert!(ct_eq(&env.key, &d.key));
        assert!(ct_eq(
            &env.confirmation,
            &key_confirmation(&d.key, b"group-1", b"call-1", 3, &d.roster_digest)
        ));
    }

    #[test]
    fn malformed_envelopes_are_rejected() {
        let d = derived(1);
        let good = encode_envelope(&d, b"g", b"c").unwrap();
        assert!(matches!(
            decode_envelope(&[]),
            Err(Error::CallKeyEnvelopeMalformed)
        ));
        assert!(matches!(
            decode_envelope(&good[..good.len() - 1]),
            Err(Error::CallKeyEnvelopeMalformed)
        ));
        let mut bad_magic = good.clone();
        bad_magic[0] ^= 0xff;
        assert!(matches!(
            decode_envelope(&bad_magic),
            Err(Error::CallKeyEnvelopeMalformed)
        ));
        let mut bad_version = good.clone();
        bad_version[4] = 0xff;
        assert!(matches!(
            decode_envelope(&bad_version),
            Err(Error::CallKeyEnvelopeMalformed)
        ));
        let mut trailing = good.clone();
        trailing.push(0);
        assert!(matches!(
            decode_envelope(&trailing),
            Err(Error::CallKeyEnvelopeMalformed)
        ));
    }

    #[test]
    fn confirmation_binds_epoch_and_roster() {
        let key = [7u8; 32];
        let a = key_confirmation(&key, b"g", b"c", 1, &[1u8; 32]);
        let b = key_confirmation(&key, b"g", b"c", 2, &[1u8; 32]);
        let c = key_confirmation(&key, b"g", b"c2", 1, &[1u8; 32]);
        let d = key_confirmation(&key, b"g", b"c", 1, &[2u8; 32]);
        assert_ne!(a, b);
        assert_ne!(a, c);
        assert_ne!(a, d);
    }

    #[test]
    fn constant_time_compare_is_correct() {
        assert!(ct_eq(b"abc", b"abc"));
        assert!(!ct_eq(b"abc", b"abd"));
        assert!(!ct_eq(b"abc", b"ab"));
        assert!(ct_eq(&[], &[]));
    }

    #[test]
    fn id_bounds_are_enforced() {
        assert!(matches!(
            validate_ids(b"g", b""),
            Err(Error::CallKeyInvalidCallId)
        ));
        assert!(matches!(
            validate_ids(b"", b"c"),
            Err(Error::CallKeyInvalidGroupId)
        ));
        assert!(validate_ids(b"g", b"c").is_ok());
        let too_long = vec![1u8; MAX_CALL_ID_LEN + 1];
        assert!(matches!(
            validate_ids(b"g", &too_long),
            Err(Error::CallKeyInvalidCallId)
        ));
    }

    #[test]
    fn registry_retires_old_epochs_and_calls() {
        let mut registry = CallKeyRegistry::default();
        registry.record(b"call", b"group", 1, &[1u8; 32]).unwrap();
        registry.record(b"call", b"group", 2, &[2u8; 32]).unwrap();
        assert!(registry.is_retired_epoch(b"call", b"group", 1));
        assert!(!registry.is_retired_epoch(b"call", b"group", 2));
        registry.retire(b"call");
        assert!(matches!(
            registry.ensure_usable(b"call", b"group"),
            Err(Error::CallKeyAlreadyUsed)
        ));
        // A terminal call retired twice (retry/duplicate callback) stays
        // retired; the tombstone is per call id, not per group.
        registry.retire(b"call");
        assert!(matches!(
            registry.ensure_usable(b"call", b"other-group"),
            Err(Error::CallKeyAlreadyUsed)
        ));
    }

    #[test]
    fn registry_retire_before_any_derivation_blocks_later_use() {
        // Hosts may observe a terminal call state (reject/cancel/timeout) before
        // the first call-key derivation. That must not leave the call re-usable:
        // one E2EE key never outlives its call.
        let mut registry = CallKeyRegistry::default();
        registry.retire(b"call-early");
        assert!(matches!(
            registry.ensure_usable(b"call-early", b"group"),
            Err(Error::CallKeyAlreadyUsed)
        ));
        // A different call is unaffected.
        assert!(registry.ensure_usable(b"call-other", b"group").is_ok());
    }

    #[test]
    fn context_and_confirmation_match_frozen_cross_platform_vectors() {
        // These are PROTOCOL constants: every device that derives a call key
        // from the same MLS epoch must produce exactly these bytes (both mobile
        // platforms call this crate through the C ABI, so a divergence here is
        // a version-skew bug). Changing the encoding is a key-schedule break:
        // bump ENVELOPE_VERSION and ship both client layers together.
        let gid = b"chat-01J8Z9K3M4N5P6Q7R8S9T0V1W2";
        let cid = b"call-01J9C4LL000000000000000000";
        let epoch = 7u64;
        let roster: [u8; 32] = core::array::from_fn(|i| i as u8);
        let context = context_bytes(gid, cid, epoch, &roster);
        assert_eq!(
            hex::encode(&context),
            "6e657875732d63616c6c2d6b65792d636f6e746578742d76310000001f636861742d30314a385a394b334d344e3550365137523853395430563157320000001f63616c6c2d30314a3943344c4c3030303030303030303030303030303030300000000000000007000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
        );
        assert_eq!(context.len(), 135);
        let key = [0x11u8; 32];
        let confirmation = key_confirmation(&key, gid, cid, epoch, &roster);
        assert_eq!(
            hex::encode(confirmation),
            "59667f74bc64e47211821101b781e1db052eadba3eea5543de64b761657f3a76",
        );
    }

    #[test]
    fn registry_rejects_one_key_for_two_calls() {
        let mut registry = CallKeyRegistry::default();
        registry.record(b"call-a", b"group", 1, &[1u8; 32]).unwrap();
        assert!(matches!(
            registry.record(b"call-b", b"group", 1, &[1u8; 32]),
            Err(Error::CallKeyReused)
        ));
        // Same triple is idempotent (reconnect / resend path).
        registry.record(b"call-a", b"group", 1, &[1u8; 32]).unwrap();
    }
}
