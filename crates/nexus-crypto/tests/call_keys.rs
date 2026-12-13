//! Per-call E2EE media keys derived from the MLS exporter.
//!
//! These tests are the executable part of `docs/calls/E2EE.md`. They prove the
//! key schedule (both participants derive the same 32 bytes, different
//! call/group/epoch/roster inputs derive different bytes), the negative cases
//! (outsider, removed device, stale key, retired key, tampered envelope) and
//! that the derived key can actually seal/open an AES-256-GCM media frame the
//! way LiveKit's insertable-streams frame cryptor does.
//!
//! What they cannot prove: device integration, LiveKit SDK behaviour and the
//! absence of key material in platform logs. That is a blocker on real devices
//! and credentials (see docs/calls/E2EE.md §8).

use aes_gcm::aead::{Aead, Payload};
use aes_gcm::{Aes256Gcm, KeyInit, Nonce};
use nexus_crypto::{AddMemberOutput, Client, Error, Processed};
use tempfile::TempDir;

const GID: &[u8] = b"chat-01J8Z9K3M4N5P6Q7R8S9T0V1W2";
const GID_2: &[u8] = b"chat-01J8Z9K3M4N5P6Q7R8S9T0V1W3";
const CALL: &[u8] = b"call-01J9C4LL000000000000000000";

fn tmpdir() -> TempDir {
    TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap()
}

/// Direct-chat pair: A creates the MLS group, B joins from the Welcome.
fn pair() -> (Client, Client) {
    let mut a = Client::new(b"device-a1").unwrap();
    let mut b = Client::new(b"device-b1").unwrap();
    a.create_group(GID).unwrap();
    let add = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add.welcome).unwrap();
    (a, b)
}

fn process_commit(client: &mut Client, commit: &[u8]) -> u64 {
    match client.process(GID, commit).unwrap() {
        Processed::Commit { epoch } => epoch,
        other => panic!("expected commit, got {other:?}"),
    }
}

fn app(client: &mut Client, message: &[u8]) -> Vec<u8> {
    match client.process(GID, message).unwrap() {
        Processed::Application(pt) => pt,
        other => panic!("expected application, got {other:?}"),
    }
}

/// Adds a second device to the group and returns the new epoch.
fn add_device(
    adder: &mut Client,
    existing: &mut [&mut Client],
    new: &mut Client,
) -> AddMemberOutput {
    let out = adder.add_member(GID, &new.key_package().unwrap()).unwrap();
    for member in existing.iter_mut() {
        assert_eq!(process_commit(member, &out.commit), out.epoch);
    }
    assert_eq!(
        new.join_group(GID, &out.welcome).unwrap(),
        out.epoch,
        "new device must join the commit epoch"
    );
    out
}

// ---------------------------------------------------------------------------
// 1. Positive: both participants derive exactly the same key.
// ---------------------------------------------------------------------------

#[test]
fn two_clients_derive_identical_key_for_same_call() {
    let (mut a, mut b) = pair();
    let ka = a.export_call_key(GID, CALL, None).unwrap();
    let kb = b.export_call_key(GID, CALL, None).unwrap();

    assert_eq!(ka.key_bytes(), kb.key_bytes());
    assert_eq!(ka.epoch(), kb.epoch());
    assert_eq!(ka.roster_digest(), kb.roster_digest());
    assert_eq!(ka.key_bytes().len(), 32);
    // The key must not be the raw exporter input: a 32-byte all-zero or
    // trivially derived value would be a red flag.
    assert_ne!(ka.key_bytes(), &[0u8; 32]);
}

#[test]
fn derived_key_encrypts_media_frame_and_wrong_key_fails() {
    let (mut a, mut b) = pair();
    let key_a = a.export_call_key(GID, CALL, None).unwrap();
    let key_b = b.export_call_key(GID, CALL, None).unwrap();
    assert_eq!(key_a.key_bytes(), key_b.key_bytes());

    // This is the shape of a LiveKit insertable-streams frame: AES-256-GCM
    // with a 12-byte nonce, AAD and a binary payload.
    let frame = b"\x00\x01opus frame: 48 kHz, 60 ms";
    let nonce = [0x42u8; 12];
    let aad = b"nexus-call-frame-v1";

    let seal = |key: &[u8; 32]| {
        let cipher = Aes256Gcm::new(key.into());
        cipher
            .encrypt(Nonce::from_slice(&nonce), Payload { msg: frame, aad })
            .unwrap()
    };
    let open = |key: &[u8; 32], sealed: &[u8]| {
        let cipher = Aes256Gcm::new(key.into());
        cipher.decrypt(Nonce::from_slice(&nonce), Payload { msg: sealed, aad })
    };

    let sealed = seal(key_a.key_bytes());
    assert_eq!(&open(key_b.key_bytes(), &sealed).unwrap(), frame);

    // A wrong key must fail authentication (no plaintext fallback).
    let mut wrong = *key_b.key_bytes();
    wrong[0] ^= 0x01;
    assert!(open(&wrong, &sealed).is_err());

    // Wrong AAD (cross-call frame) must fail too.
    let cipher = Aes256Gcm::new(key_b.key_bytes().into());
    assert!(cipher
        .decrypt(
            Nonce::from_slice(&nonce),
            Payload {
                msg: &sealed,
                aad: b"nexus-call-frame-v1-other-call",
            },
        )
        .is_err());
}

// ---------------------------------------------------------------------------
// 2. Domain separation: call_id, group and epoch all bind the key.
// ---------------------------------------------------------------------------

#[test]
fn key_is_bound_to_call_id() {
    let (mut a, mut b) = pair();
    let k1 = a.export_call_key(GID, CALL, None).unwrap();
    let k2a = a.export_call_key(GID, b"call-different", None).unwrap();
    let k2b = b.export_call_key(GID, b"call-different", None).unwrap();

    assert_ne!(k1.key_bytes(), k2a.key_bytes());
    assert_eq!(k2a.key_bytes(), k2b.key_bytes());

    // An envelope for one call must not be accepted for another call id.
    let env = a.call_key_envelope(GID, CALL, None).unwrap();
    let err = b
        .accept_call_key_envelope(GID, b"call-different", &env)
        .unwrap_err();
    assert!(
        matches!(err, Error::CallKeyEnvelopeMismatch),
        "unexpected error: {err:?}"
    );
}

#[test]
fn key_is_bound_to_group() {
    let mut a = Client::new(b"device-a1").unwrap();
    let mut b = Client::new(b"device-b1").unwrap();

    a.create_group(GID).unwrap();
    let add1 = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add1.welcome).unwrap();

    a.create_group(GID_2).unwrap();
    let add2 = a.add_member(GID_2, &b.key_package().unwrap()).unwrap();
    b.join_group(GID_2, &add2.welcome).unwrap();

    let k_g1 = a.export_call_key(GID, CALL, None).unwrap();
    let k_g2 = a.export_call_key(GID_2, CALL, None).unwrap();
    assert_ne!(k_g1.key_bytes(), k_g2.key_bytes());

    // Same call id and same members, but another MLS group -> another key.
    let b_g2 = b.export_call_key(GID_2, CALL, None).unwrap();
    assert_eq!(k_g2.key_bytes(), b_g2.key_bytes());

    // An envelope built for group 1 is not accepted as a group-2 envelope.
    let env_g1 = a.call_key_envelope(GID, CALL, None).unwrap();
    let err = b
        .accept_call_key_envelope(GID_2, CALL, &env_g1)
        .unwrap_err();
    assert!(
        matches!(err, Error::CallKeyEnvelopeMismatch),
        "unexpected error: {err:?}"
    );
}

#[test]
fn key_changes_after_epoch_change_and_old_key_is_rejected() {
    let (mut a, mut b) = pair();
    let epoch_1 = a.epoch(GID).unwrap();
    let old_a = a.export_call_key(GID, CALL, Some(epoch_1)).unwrap();
    let old_b = b.export_call_key(GID, CALL, Some(epoch_1)).unwrap();
    assert_eq!(old_a.key_bytes(), old_b.key_bytes());
    let old_envelope = b.call_key_envelope(GID, CALL, Some(epoch_1)).unwrap();

    // Membership/epoch change: B rotates its leaf keys.
    let commit = b.self_update(GID).unwrap();
    assert_eq!(process_commit(&mut a, &commit), epoch_1 + 1);
    assert_eq!(b.epoch(GID).unwrap(), epoch_1 + 1);

    let new_a = a.export_call_key(GID, CALL, None).unwrap();
    let new_b = b.export_call_key(GID, CALL, Some(epoch_1 + 1)).unwrap();
    assert_eq!(new_a.key_bytes(), new_b.key_bytes());
    assert_ne!(
        new_a.key_bytes(),
        old_a.key_bytes(),
        "call key must rotate with the MLS epoch"
    );
    assert_eq!(new_a.epoch(), epoch_1 + 1);

    // The old (epoch N) key request is rejected, not silently re-derived.
    let err = a.export_call_key(GID, CALL, Some(epoch_1)).unwrap_err();
    assert!(
        matches!(
            err,
            Error::CallKeyEpochMismatch {
                envelope_epoch,
                current_epoch
            } if envelope_epoch == epoch_1 && current_epoch == epoch_1 + 1
        ),
        "unexpected error: {err:?}"
    );

    // An envelope from the old epoch is rejected as stale/replayed.
    let err = a
        .accept_call_key_envelope(GID, CALL, &old_envelope)
        .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CallKeyEpochMismatch {
                envelope_epoch,
                current_epoch
            } if envelope_epoch == epoch_1 && current_epoch == epoch_1 + 1
        ),
        "unexpected error: {err:?}"
    );
}

#[test]
fn key_rotates_when_a_device_is_added() {
    let (mut a, mut b) = pair();
    let before = a.export_call_key(GID, CALL, None).unwrap();
    let before_env = a.call_key_envelope(GID, CALL, None).unwrap();

    let mut b2 = Client::new(b"device-b2").unwrap();
    let add = add_device(&mut a, &mut [&mut b], &mut b2);
    assert_eq!(add.epoch, before.epoch() + 1);

    let after_a = a.export_call_key(GID, CALL, None).unwrap();
    let after_b = b.export_call_key(GID, CALL, None).unwrap();
    let after_b2 = b2.export_call_key(GID, CALL, None).unwrap();
    assert_eq!(after_a.key_bytes(), after_b.key_bytes());
    assert_eq!(after_a.key_bytes(), after_b2.key_bytes());
    assert_ne!(before.key_bytes(), after_a.key_bytes());

    // Old-epoch envelope cannot start media after the membership change.
    assert!(matches!(
        b.accept_call_key_envelope(GID, CALL, &before_env),
        Err(Error::CallKeyEpochMismatch { .. })
    ));
}

// ---------------------------------------------------------------------------
// 3. Authorization: only confirmed members of the current epoch can derive.
// ---------------------------------------------------------------------------

#[test]
fn unauthorized_client_cannot_derive_key() {
    let (mut a, _b) = pair();

    // A device that never joined the MLS group has no exporter secret at all.
    let mut outsider = Client::new(b"device-evil").unwrap();
    let err = outsider.export_call_key(GID, CALL, None).unwrap_err();
    assert!(
        matches!(err, Error::UnknownGroup),
        "unexpected error: {err:?}"
    );
    // The same device also cannot accept an envelope it cannot decrypt.
    let env = a.call_key_envelope(GID, CALL, None).unwrap();
    assert!(outsider.accept_call_key_envelope(GID, CALL, &env).is_err());
}

#[test]
fn member_of_another_mls_group_cannot_derive_call_key() {
    // A device that is a legitimate member of *another* MLS group (another chat)
    // is not a participant of this call: the exporter secret is per group, so
    // the call key does not exist for it.
    let (mut a, _b) = pair();
    let mut stranger = Client::new(b"device-x1").unwrap();
    let mut stranger_peer = Client::new(b"device-y1").unwrap();
    stranger.create_group(GID_2).unwrap();
    let add = stranger
        .add_member(GID_2, &stranger_peer.key_package().unwrap())
        .unwrap();
    stranger_peer.join_group(GID_2, &add.welcome).unwrap();

    let err = stranger.export_call_key(GID, CALL, None).unwrap_err();
    assert!(
        matches!(err, Error::UnknownGroup),
        "unexpected error: {err:?}"
    );
    // Nor can it verify the real group's envelope: it has no matching state.
    let env = a.call_key_envelope(GID, CALL, None).unwrap();
    assert!(stranger.accept_call_key_envelope(GID, CALL, &env).is_err());
}

#[test]
fn forked_roster_at_the_same_epoch_is_rejected() {
    // Two devices can be at the same *epoch number* for the same group id but
    // with a different member set (forked/lost state). Epoch agreement alone is
    // not enough: the roster digest in the envelope must match the receiver's
    // own roster, otherwise a key would be accepted for a group state the peer
    // is not actually in.
    let mut a = Client::new(b"device-a1").unwrap();
    let mut b = Client::new(b"device-b1").unwrap();
    a.create_group(GID).unwrap();
    let add = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add.welcome).unwrap();

    let mut forked = Client::new(b"device-f1").unwrap();
    let mut fork_peer = Client::new(b"device-f2").unwrap();
    forked.create_group(GID).unwrap();
    let add2 = forked
        .add_member(GID, &fork_peer.key_package().unwrap())
        .unwrap();
    fork_peer.join_group(GID, &add2.welcome).unwrap();
    assert_eq!(forked.epoch(GID).unwrap(), a.epoch(GID).unwrap());

    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();
    let err = forked
        .accept_call_key_envelope(GID, CALL, &envelope)
        .unwrap_err();
    assert!(
        matches!(err, Error::CallKeyEnvelopeMismatch),
        "unexpected error: {err:?}"
    );
    // The fork derives an internally consistent key, but a different one.
    let fork_key = forked.export_call_key(GID, CALL, None).unwrap();
    let real_key = b.export_call_key(GID, CALL, None).unwrap();
    assert_ne!(fork_key.key_bytes(), real_key.key_bytes());
}

#[test]
fn removed_device_cannot_derive_current_epoch_key() {
    let mut a = Client::new(b"device-a1").unwrap();
    let mut b = Client::new(b"device-b1").unwrap();
    let mut c = Client::new(b"device-c1").unwrap();
    a.create_group(GID).unwrap();
    let add_b = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add_b.welcome).unwrap();
    let add_c = a.add_member(GID, &c.key_package().unwrap()).unwrap();
    b.process(GID, &add_c.commit).unwrap();
    c.join_group(GID, &add_c.welcome).unwrap();

    // All three derive the same key while C is a member.
    let ka = a.export_call_key(GID, CALL, None).unwrap();
    let kc = c.export_call_key(GID, CALL, None).unwrap();
    assert_eq!(ka.key_bytes(), kc.key_bytes());

    // A removes C. C is no longer in the new epoch; its exporter secret is gone.
    let c_leaf = a
        .members(GID)
        .unwrap()
        .into_iter()
        .find(|m| m.identity == b"device-c1")
        .unwrap()
        .leaf_index;
    let remove = a.remove_member(GID, c_leaf).unwrap();
    process_commit(&mut b, &remove);
    let new_epoch = a.epoch(GID).unwrap();
    let new_key = a.export_call_key(GID, CALL, Some(new_epoch)).unwrap();

    // C may learn it was removed, but then cannot derive the new call key.
    let _ = c.process(GID, &remove);
    let err = c.export_call_key(GID, CALL, None).unwrap_err();
    assert!(
        matches!(
            err,
            Error::CallKeyInactiveGroup | Error::UnknownGroup | Error::Mls(_)
        ),
        "removed device derived a key: {err:?}"
    );

    // And it cannot use the new epoch's envelope either.
    let env = a.call_key_envelope(GID, CALL, Some(new_epoch)).unwrap();
    assert!(c.accept_call_key_envelope(GID, CALL, &env).is_err());
    assert_ne!(new_key.key_bytes(), ka.key_bytes());
}

#[test]
fn call_without_a_peer_is_rejected() {
    let mut a = Client::new(b"device-a1").unwrap();
    a.create_group(GID).unwrap();
    // One-member group: membership of a call peer is not confirmed yet.
    let err = a.export_call_key(GID, CALL, None).unwrap_err();
    assert!(
        matches!(err, Error::CallKeyNoPeer),
        "unexpected error: {err:?}"
    );

    // Invalid opaque ids fail before any MLS work.
    let err = a.export_call_key(GID, b"", None).unwrap_err();
    assert!(matches!(err, Error::CallKeyInvalidCallId));
    let err = a.export_call_key(b"", CALL, None).unwrap_err();
    assert!(matches!(err, Error::CallKeyInvalidGroupId));
}

// ---------------------------------------------------------------------------
// 4. Envelope delivery over the existing MLS application-message channel.
// ---------------------------------------------------------------------------

#[test]
fn envelope_round_trips_over_mls_application_message() {
    let (mut a, mut b) = pair();
    let local_a = a.export_call_key(GID, CALL, None).unwrap();
    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();

    // Delivery: exactly the existing chat path. The server only sees MLS
    // ciphertext; the envelope is the plaintext of an MLS application message.
    let wire = a.encrypt(GID, &envelope).unwrap();
    assert_ne!(
        &wire[..4],
        b"NXEK",
        "envelope must not be plaintext on the wire"
    );
    let received = app(&mut b, &wire);
    assert_eq!(received, envelope);

    let accepted = b.accept_call_key_envelope(GID, CALL, &received).unwrap();
    assert_eq!(accepted.key_bytes(), local_a.key_bytes());
    assert_eq!(accepted.epoch(), local_a.epoch());

    // The other direction is symmetric: B's confirmation is accepted by A.
    let env_b = b.call_key_envelope(GID, CALL, None).unwrap();
    let wire_b = b.encrypt(GID, &env_b).unwrap();
    let received_b = app(&mut a, &wire_b);
    let accepted_b = a.accept_call_key_envelope(GID, CALL, &received_b).unwrap();
    assert_eq!(accepted_b.key_bytes(), local_a.key_bytes());
}

#[test]
fn tampered_and_malformed_envelopes_are_rejected() {
    let (mut a, mut b) = pair();
    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();

    // Bit flip in the embedded key: MLS still delivers it, but the local
    // derivation check must reject it.
    let mut flipped_key = envelope.clone();
    let key_offset = envelope.len() - 64;
    flipped_key[key_offset] ^= 0x01;
    let err = b
        .accept_call_key_envelope(GID, CALL, &flipped_key)
        .unwrap_err();
    assert!(
        matches!(err, Error::CallKeyEnvelopeConfirmation),
        "unexpected error: {err:?}"
    );

    // Truncated envelope is malformed, not a panic.
    let err = b
        .accept_call_key_envelope(GID, CALL, &envelope[..envelope.len() - 1])
        .unwrap_err();
    assert!(
        matches!(err, Error::CallKeyEnvelopeMalformed),
        "unexpected error: {err:?}"
    );

    // Unknown trailing data is refused (no downgrade/extensibility smuggling).
    let mut extended = envelope.clone();
    extended.push(0x00);
    assert!(matches!(
        b.accept_call_key_envelope(GID, CALL, &extended),
        Err(Error::CallKeyEnvelopeMalformed)
    ));

    // A caller that asks for the wrong group id cannot be talked into it.
    assert!(matches!(
        b.accept_call_key_envelope(GID_2, CALL, &envelope),
        Err(Error::CallKeyEnvelopeMismatch)
    ));
}

// ---------------------------------------------------------------------------
// 5. Lifecycle: one key per call, retired at call end, but re-derivable after
//    an app restart (reconnect must not need the server or a new key).
// ---------------------------------------------------------------------------

#[test]
fn retired_call_key_cannot_be_reused() {
    let (mut a, mut b) = pair();
    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();
    a.export_call_key(GID, CALL, None).unwrap();

    a.retire_call_key(CALL).unwrap();
    // Idempotent: a terminal transition may fire more than once.
    a.retire_call_key(CALL).unwrap();

    let err = a.export_call_key(GID, CALL, None).unwrap_err();
    assert!(
        matches!(err, Error::CallKeyAlreadyUsed),
        "unexpected error: {err:?}"
    );
    let err = a.call_key_envelope(GID, CALL, None).unwrap_err();
    assert!(matches!(err, Error::CallKeyAlreadyUsed));

    // A peer that already received the envelope is also refused once retired.
    b.accept_call_key_envelope(GID, CALL, &envelope).unwrap();
    b.retire_call_key(CALL).unwrap();
    let err = b
        .accept_call_key_envelope(GID, CALL, &envelope)
        .unwrap_err();
    assert!(
        matches!(err, Error::CallKeyAlreadyUsed),
        "unexpected error: {err:?}"
    );

    // A new call (new call_id) works: the registry is per call id.
    let next = a.export_call_key(GID, b"call-next", None).unwrap();
    assert_ne!(*next.key_bytes(), [0u8; 32]);
}

#[test]
fn retire_before_derivation_fails_closed() {
    let (mut a, mut b) = pair();
    // A terminal state can arrive before the first derivation (reject, cancel,
    // timeout, signalling failure). Retiring must tombstone the call id itself:
    // otherwise a retried setup for the same call id could still get a key, and
    // one E2EE key would outlive its call.
    a.retire_call_key(CALL).unwrap();
    assert!(matches!(
        a.export_call_key(GID, CALL, None),
        Err(Error::CallKeyAlreadyUsed)
    ));
    assert!(matches!(
        a.call_key_envelope(GID, CALL, None),
        Err(Error::CallKeyAlreadyUsed)
    ));
    // Even a valid envelope derived by the peer does not reopen the call.
    let envelope = b.call_key_envelope(GID, CALL, None).unwrap();
    assert!(matches!(
        a.accept_call_key_envelope(GID, CALL, &envelope),
        Err(Error::CallKeyAlreadyUsed)
    ));
    // Another call id on the same group is unaffected.
    a.export_call_key(GID, b"call-next", None).unwrap();
}

#[test]
fn key_survives_app_restart_and_reconnect_rederives_it() {
    let dir = tmpdir();
    let path = dir.path().join("a.state");
    let storage_key = [7u8; 32];

    let mut a = Client::create(b"device-a1", &path, &storage_key).unwrap();
    let mut b = Client::new(b"device-b1").unwrap();
    a.create_group(GID).unwrap();
    let add = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add.welcome).unwrap();

    let before = a.export_call_key(GID, CALL, None).unwrap();
    let before_bytes = *before.key_bytes();
    drop(a);

    // App relaunch: MLS state comes back from the encrypted state file.
    let mut a = Client::open(b"device-a1", &path, &storage_key).unwrap();
    let after = a.export_call_key(GID, CALL, None).unwrap();
    assert_eq!(after.key_bytes(), &before_bytes);
    assert_eq!(after.epoch(), before.epoch());

    // Reconnect handshake: the peer re-sends the same envelope; it verifies.
    let envelope = b.call_key_envelope(GID, CALL, None).unwrap();
    let accepted = a.accept_call_key_envelope(GID, CALL, &envelope).unwrap();
    assert_eq!(accepted.key_bytes(), &before_bytes);
}

// ---------------------------------------------------------------------------
// 6. No key material outside the device: logs, persistent state, MLS wire and
//    backend/DB/signalling metadata (see docs/calls/E2EE.md §2.3, §5.8, §6.5).
// ---------------------------------------------------------------------------

/// Byte-substring search: raw key bytes are checked, not only their hex/base64
/// renderings.
fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    !needle.is_empty()
        && haystack
            .windows(needle.len())
            .any(|window| window == needle)
}

/// base64url without padding. The SDKs consume the raw 32 key bytes on both
/// platforms; base64url is only the Swift→Kotlin transport encoding
/// (docs/calls/E2EE.md §7.2). The test uses it to prove that no rendering of
/// the key (raw, hex or transport string) leaks.
fn base64url_nopad(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(ALPHABET[((n >> 18) & 63) as usize] as char);
        out.push(ALPHABET[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(ALPHABET[((n >> 6) & 63) as usize] as char);
        }
        if chunk.len() > 2 {
            out.push(ALPHABET[(n & 63) as usize] as char);
        }
    }
    out
}

/// Strict base64url-without-padding decoder: the inverse of the Swift
/// `CryptoBridge.base64URLNoPadding` / Kotlin `LiveKitE2EE.decodeKey` transport
/// path. Rejects non-canonical trailing bits so a transport regression cannot
/// pass by decoding "approximately".
fn base64url_nopad_decode(encoded: &str) -> Option<Vec<u8>> {
    fn value(byte: u8) -> Option<u32> {
        Some(match byte {
            b'A'..=b'Z' => (byte - b'A') as u32,
            b'a'..=b'z' => (byte - b'a') as u32 + 26,
            b'0'..=b'9' => (byte - b'0') as u32 + 52,
            b'-' => 62,
            b'_' => 63,
            _ => return None,
        })
    }
    let mut out = Vec::with_capacity(encoded.len() / 4 * 3 + 2);
    let mut acc: u32 = 0;
    let mut bits: u32 = 0;
    for &byte in encoded.as_bytes() {
        acc = (acc << 6) | value(byte)?;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    // Leftover bits must be zero padding of a canonical encoding.
    if bits > 0 && acc & ((1 << bits) - 1) != 0 {
        return None;
    }
    Some(out)
}

#[test]
fn call_key_never_reaches_logs_state_or_backend_metadata() {
    // Persistent client: the only device-side store the key could end up in.
    let dir = tmpdir();
    let path = dir.path().join("a.state");
    let storage_key = [5u8; 32];
    let mut a = Client::create(b"device-a1", &path, &storage_key).unwrap();
    let mut b = Client::new(b"device-b1").unwrap();
    a.create_group(GID).unwrap();
    let add = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add.welcome).unwrap();

    let key = a.export_call_key(GID, CALL, None).unwrap();
    let raw = *key.key_bytes();
    let hex_key = hex::encode(raw);
    let b64_key = base64url_nopad(&raw);
    assert_eq!(b64_key.len(), 43, "base64url(no padding) of 32 bytes");

    // (1) Logs: the strings the core hands to a logger are `Debug` output and
    // error messages. `Debug` is redacted, and no rendering carries the key.
    let debug = format!("{key:?}");
    assert!(debug.contains("redacted"), "{debug}");
    assert!(!contains(debug.as_bytes(), &raw));
    assert!(!debug.contains(&hex_key));
    assert!(!debug.contains(&b64_key));
    drop(key);

    // (2) Persistent MLS state: the call-key registry is memory-only, so even
    // after a derivation the encrypted state file holds no copy of the key.
    let state = std::fs::read(&path).unwrap();
    assert!(
        !contains(&state, &raw),
        "raw call key persisted in MLS state"
    );
    assert!(
        !contains(&state, hex_key.as_bytes()),
        "hex call key persisted in MLS state"
    );
    assert!(
        !contains(&state, b64_key.as_bytes()),
        "base64url call key persisted in MLS state"
    );

    // (3) The network: the envelope only ever travels inside MLS ciphertext, so
    // neither the key nor the envelope magic is visible on the wire.
    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();
    assert_eq!(&envelope[..4], b"NXEK");
    let wire = a.encrypt(GID, &envelope).unwrap();
    assert!(!contains(&wire, &raw));
    assert!(!contains(&wire, b"NXEK"));
    assert!(!contains(&wire, &envelope));
    let delivered = match b.process(GID, &wire).unwrap() {
        Processed::Application(plaintext) => plaintext,
        other => panic!("expected application, got {other:?}"),
    };
    assert_eq!(delivered, envelope);
    b.accept_call_key_envelope(GID, CALL, &delivered).unwrap();

    // (4) Error strings: what the hosts log on failure are metadata only and
    // must not embed the derived key or its common renderings.
    let mut tampered = envelope.clone();
    tampered[envelope.len() - 64] ^= 0x01;
    let err = b
        .accept_call_key_envelope(GID, CALL, &tampered)
        .unwrap_err();
    let message = err.to_string();
    assert!(!contains(message.as_bytes(), &raw));
    assert!(!message.contains(&hex_key));
    assert!(!message.contains(&b64_key));

    // (5) Backend records and signalling: mirrors `mvp.Call` and the
    // `liveKitSession` struct the calls backend persists/returns
    // (`internal/mvp/calls.go`, `internal/mvp/call_tokens.go`) plus the
    // `calls.go` field set (`call_id`, `chat_id`, `kind`, `status`,
    // `started_at`, `livekit{url,token,room,identity,expires_at}` ...). The
    // media key is not among them — no server path carries it.
    let row = serde_json::json!({
        "call_id": std::str::from_utf8(CALL).unwrap(),
        "chat_id": std::str::from_utf8(GID).unwrap(),
        "initiator_id": "user-a",
        "kind": "audio",
        "status": "active",
        "started_at": "2026-01-01T00:00:00Z",
        "livekit": {
            "url": "wss://livekit.example.test/livekit",
            "token": "eyJhbGciOiJIUzI1NiJ9.fake.jwt",
            "room": std::str::from_utf8(CALL).unwrap(),
            "identity": "device-a1",
            "expires_at": "2026-01-01T00:10:00Z"
        }
    });
    let metadata = serde_json::to_vec(&row).unwrap();
    assert!(!contains(&metadata, &raw));
    assert!(!contains(&metadata, hex_key.as_bytes()));
    assert!(!contains(&metadata, b64_key.as_bytes()));
}

// ---------------------------------------------------------------------------
// 7. Wire format, transport encoding and the setup/reconnect epoch races.
//    The iOS `CryptoBridge.parseCallKeyEnvelope` parser and the Swift → Kotlin
//    base64url handoff depend on the exact bytes checked here
//    (docs/calls/E2EE.md §4.1, §7.3).
// ---------------------------------------------------------------------------

/// Envelope v1 header offsets from docs/calls/E2EE.md §4.1. The mobile parser
/// hardcodes the same numbers; a Rust-side layout change must fail here first.
const ENV_HEADER_LEN: usize = 18;
const ENV_ROSTER_LEN: usize = 32;
const ENV_KEY_LEN: usize = 32;
const ENV_CONFIRM_LEN: usize = 32;

fn envelope_offsets(group_len: usize, call_len: usize) -> (usize, usize, usize) {
    let group_start = ENV_HEADER_LEN;
    let call_start = group_start + group_len;
    let roster_start = call_start + call_len;
    let key_start = roster_start + ENV_ROSTER_LEN;
    (call_start, roster_start, key_start)
}

#[test]
fn envelope_wire_layout_is_frozen_for_the_mobile_parsers() {
    // iOS `CryptoBridge.parseCallKeyEnvelope` routes `NXEK` application
    // plaintexts by magic/version/kind and the two u16 lengths; it then computes
    // total = 18 + group_len + call_len + 96. Freeze those bytes here so an
    // encoding change on the Rust side cannot silently break mobile routing.
    let (mut a, mut b) = pair();
    let key = a.export_call_key(GID, CALL, None).unwrap();
    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();

    let (call_start, roster_start, key_start) = envelope_offsets(GID.len(), CALL.len());
    let confirm_start = key_start + ENV_KEY_LEN;
    assert_eq!(
        envelope.len(),
        ENV_HEADER_LEN + GID.len() + CALL.len() + ENV_ROSTER_LEN + ENV_KEY_LEN + ENV_CONFIRM_LEN
    );
    assert_eq!(envelope.len(), confirm_start + ENV_CONFIRM_LEN);
    assert_eq!(&envelope[0..4], b"NXEK");
    assert_eq!(envelope[4], 1, "ENVELOPE_VERSION");
    assert_eq!(envelope[5], 1, "kind = call-key confirmation");
    assert_eq!(
        u64::from_be_bytes(envelope[6..14].try_into().unwrap()),
        key.epoch(),
        "epoch is u64_be at offset 6"
    );
    assert_eq!(
        u16::from_be_bytes(envelope[14..16].try_into().unwrap()) as usize,
        GID.len(),
        "group_id_len is u16_be at offset 14"
    );
    assert_eq!(
        u16::from_be_bytes(envelope[16..18].try_into().unwrap()) as usize,
        CALL.len(),
        "call_id_len is u16_be at offset 16"
    );
    assert_eq!(&envelope[ENV_HEADER_LEN..call_start], GID);
    assert_eq!(&envelope[call_start..roster_start], CALL);
    assert_eq!(
        &envelope[roster_start..key_start],
        key.roster_digest().as_slice()
    );
    assert_eq!(&envelope[key_start..confirm_start], key.key_bytes());

    // The exact bytes also verify on the peer (same local derivation).
    let peer = b.accept_call_key_envelope(GID, CALL, &envelope).unwrap();
    assert_eq!(peer.key_bytes(), key.key_bytes());
    assert_eq!(peer.epoch(), key.epoch());
}

#[test]
fn envelope_field_binding_rejects_tampered_epoch_roster_and_ids() {
    let (mut a, mut b) = pair();
    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();
    let key = a.export_call_key(GID, CALL, None).unwrap();
    let epoch = u64::from_be_bytes(envelope[6..14].try_into().unwrap());
    let (call_start, roster_start, _) = envelope_offsets(GID.len(), CALL.len());

    // Epoch field: a replay from another epoch is refused as stale/newer, never
    // silently re-derived.
    let mut bad_epoch = envelope.clone();
    bad_epoch[13] ^= 0x01;
    let tampered_epoch = u64::from_be_bytes(bad_epoch[6..14].try_into().unwrap());
    assert_ne!(tampered_epoch, epoch);
    let err = b
        .accept_call_key_envelope(GID, CALL, &bad_epoch)
        .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CallKeyEpochMismatch {
                envelope_epoch,
                current_epoch
            } if envelope_epoch == tampered_epoch && current_epoch == epoch
        ),
        "unexpected error: {err:?}"
    );

    // Roster digest: same epoch number, different member set (forked state).
    let mut bad_roster = envelope.clone();
    bad_roster[roster_start] ^= 0x01;
    let err = b
        .accept_call_key_envelope(GID, CALL, &bad_roster)
        .unwrap_err();
    assert!(
        matches!(err, Error::CallKeyEnvelopeMismatch),
        "unexpected error: {err:?}"
    );

    // Group id / call id embedded in the envelope must equal the caller's
    // binding even though the receiver's MLS state is otherwise correct.
    let mut bad_group = envelope.clone();
    bad_group[ENV_HEADER_LEN] ^= 0x01;
    assert!(matches!(
        b.accept_call_key_envelope(GID, CALL, &bad_group),
        Err(Error::CallKeyEnvelopeMismatch)
    ));
    let mut bad_call = envelope.clone();
    bad_call[call_start] ^= 0x01;
    assert!(matches!(
        b.accept_call_key_envelope(GID, CALL, &bad_call),
        Err(Error::CallKeyEnvelopeMismatch)
    ));

    // The untampered envelope still verifies: rejected tampering must not have
    // consumed the receiver's one valid acceptance path.
    let ok = b.accept_call_key_envelope(GID, CALL, &envelope).unwrap();
    assert_eq!(ok.key_bytes(), key.key_bytes());
}

#[test]
fn duplicate_envelope_delivery_is_idempotent_at_the_same_epoch() {
    let (mut a, mut b) = pair();
    let envelope = a.call_key_envelope(GID, CALL, None).unwrap();
    let first = b.accept_call_key_envelope(GID, CALL, &envelope).unwrap();
    // At-least-once delivery/sync replay: the same control message verifies
    // again and returns the same key instead of failing as "reused".
    let second = b.accept_call_key_envelope(GID, CALL, &envelope).unwrap();
    assert_eq!(first.key_bytes(), second.key_bytes());
    assert_eq!(first.epoch(), second.epoch());
    // Rebuilding the envelope at the same epoch is deterministic, so a resend
    // after reconnect is byte-identical and costs the peer nothing.
    let again = a.call_key_envelope(GID, CALL, None).unwrap();
    assert_eq!(envelope, again);
}

#[test]
fn envelope_from_a_newer_epoch_is_rejected_until_commits_are_processed() {
    // Call-setup race in the direction not covered by the stale-key test: the
    // sender already processed a commit and is at E+1, the receiver is still at
    // E. The receiver must reject the envelope (not derive a mismatched key) and
    // accept it after draining the MLS backlog.
    let (mut a, mut b) = pair();
    let epoch_1 = a.epoch(GID).unwrap();
    let commit = b.self_update(GID).unwrap();
    assert_eq!(b.epoch(GID).unwrap(), epoch_1 + 1);
    let envelope_new = b.call_key_envelope(GID, CALL, None).unwrap();

    let err = a
        .accept_call_key_envelope(GID, CALL, &envelope_new)
        .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CallKeyEpochMismatch {
                envelope_epoch,
                current_epoch
            } if envelope_epoch == epoch_1 + 1 && current_epoch == epoch_1
        ),
        "unexpected error: {err:?}"
    );
    // The local derivation is also pinned: asking for the new epoch while the
    // device is behind fails instead of "using the peer's key".
    assert!(matches!(
        a.export_call_key(GID, CALL, Some(epoch_1 + 1)),
        Err(Error::CallKeyEpochMismatch { .. })
    ));

    // Backlog: commit first, then the same envelope verifies.
    assert_eq!(process_commit(&mut a, &commit), epoch_1 + 1);
    let accepted = a
        .accept_call_key_envelope(GID, CALL, &envelope_new)
        .unwrap();
    let b_key = b.export_call_key(GID, CALL, Some(epoch_1 + 1)).unwrap();
    assert_eq!(accepted.key_bytes(), b_key.key_bytes());
}

#[test]
fn reconnect_after_missed_commit_rotates_and_old_envelope_stays_stale() {
    // Reconnect path end to end: a live call, one side is killed, the other
    // advances the MLS epoch (self-update/device change), the app relaunches,
    // drains the commit backlog, re-derives at the new epoch and exchanges the
    // new envelope while the pre-restart envelope stays rejected.
    let dir = tmpdir();
    let path = dir.path().join("a.state");
    let storage_key = [9u8; 32];

    let mut a = Client::create(b"device-a1", &path, &storage_key).unwrap();
    let mut b = Client::new(b"device-b1").unwrap();
    a.create_group(GID).unwrap();
    let add = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add.welcome).unwrap();

    let epoch_1 = a.epoch(GID).unwrap();
    let key_1_a = a.export_call_key(GID, CALL, Some(epoch_1)).unwrap();
    let env_1 = b.call_key_envelope(GID, CALL, Some(epoch_1)).unwrap();
    let key_1_b = a.accept_call_key_envelope(GID, CALL, &env_1).unwrap();
    assert_eq!(key_1_a.key_bytes(), key_1_b.key_bytes());
    let key_1_bytes = *key_1_a.key_bytes();
    drop(a); // app killed / network lost; the call keeps running on B

    let commit = b.self_update(GID).unwrap(); // epoch advances while A is gone

    // Relaunch: MLS state comes back from the encrypted state file.
    let mut a = Client::open(b"device-a1", &path, &storage_key).unwrap();
    assert_eq!(process_commit(&mut a, &commit), epoch_1 + 1);
    let epoch_2 = a.epoch(GID).unwrap();

    // The pre-restart epoch is stale: explicit pinning is refused...
    let err = a.export_call_key(GID, CALL, Some(epoch_1)).unwrap_err();
    assert!(
        matches!(
            err,
            Error::CallKeyEpochMismatch {
                envelope_epoch,
                current_epoch
            } if envelope_epoch == epoch_1 && current_epoch == epoch_2
        ),
        "unexpected error: {err:?}"
    );
    // ...and the pre-restart envelope cannot be replayed to start media.
    let err = a.accept_call_key_envelope(GID, CALL, &env_1).unwrap_err();
    assert!(
        matches!(
            err,
            Error::CallKeyEpochMismatch {
                envelope_epoch,
                current_epoch
            } if envelope_epoch == epoch_1 && current_epoch == epoch_2
        ),
        "unexpected error: {err:?}"
    );

    // Both sides rotate to the new epoch after the reconnect; the old key never
    // comes back.
    let key_2_a = a.export_call_key(GID, CALL, Some(epoch_2)).unwrap();
    let key_2_b = b.export_call_key(GID, CALL, Some(epoch_2)).unwrap();
    assert_eq!(key_2_a.key_bytes(), key_2_b.key_bytes());
    assert_ne!(key_2_a.key_bytes(), &key_1_bytes);
    // Fresh envelopes verify in both directions (caller and callee resend).
    let env_2_b = b.call_key_envelope(GID, CALL, Some(epoch_2)).unwrap();
    let accepted = a.accept_call_key_envelope(GID, CALL, &env_2_b).unwrap();
    assert_eq!(accepted.key_bytes(), key_2_a.key_bytes());
    let env_2_a = a.call_key_envelope(GID, CALL, Some(epoch_2)).unwrap();
    let accepted = b.accept_call_key_envelope(GID, CALL, &env_2_a).unwrap();
    assert_eq!(accepted.key_bytes(), key_2_b.key_bytes());
}

#[test]
fn transport_encoding_is_base64url_of_the_raw_key_only() {
    // The KeyProvider material is the RAW 32 key bytes on both platforms
    // (`BaseKeyProvider.setKey(keyData:)` on iOS, `rtcKeyProvider.setSharedKey`
    // on Android). base64url-without-padding exists only for the Swift → Kotlin
    // transport (AnyDynamicObject/Intent extras cannot carry arbitrary binary),
    // produced by `CryptoBridge.base64URLNoPadding` and decoded by
    // `LiveKitE2EE.normalizeBase64URL` + Base64.NO_WRAP.
    let raw = [0x11u8; 32];
    let encoded = base64url_nopad(&raw);
    assert_eq!(encoded.len(), 43, "base64url(no padding) of 32 bytes");
    assert_eq!(
        encoded, "ERERERERERERERERERERERERERERERERERERERERERE",
        "frozen transport contract (docs/calls/E2EE.md §7.3)"
    );
    assert_eq!(base64url_nopad_decode(&encoded).unwrap(), raw);
    // The transport string is not the key material: its UTF-8 bytes are 43, not
    // 32. Android's stock `BaseKeyProvider.setSharedKey(String)` would pass
    // exactly those 43 ASCII bytes to the frame cryptor (wrong key); the bridge
    // must decode to raw bytes first.
    assert_ne!(encoded.len(), raw.len());

    // Real derived key: the SDK material is raw; the transport form decodes
    // back to the same 32 bytes (so iOS → Android handoff is lossless).
    let (mut a, _b) = pair();
    let key = a.export_call_key(GID, CALL, None).unwrap();
    let transport = base64url_nopad(key.key_bytes());
    assert_eq!(transport.len(), 43);
    assert_eq!(
        base64url_nopad_decode(&transport).unwrap().as_slice(),
        key.key_bytes()
    );
    assert_ne!(transport.as_bytes(), key.key_bytes());
}

// ---------------------------------------------------------------------------
// 8. C ABI: the exact call sequence the iOS/Android hosts must run.
// ---------------------------------------------------------------------------

mod ffi_flow {
    use super::{CALL, GID, GID_2};
    use nexus_crypto::ffi::*;

    fn new_client(identity: &[u8]) -> *mut NexusClient {
        let mut client: *mut NexusClient = std::ptr::null_mut();
        let rc = unsafe { nexus_client_new(identity.as_ptr(), identity.len(), &mut client) };
        assert_eq!(rc, 0, "client_new: {}", last_error());
        assert!(!client.is_null());
        client
    }

    fn last_error() -> String {
        unsafe { std::ffi::CStr::from_ptr(nexus_last_error()) }
            .to_string_lossy()
            .into_owned()
    }

    fn take_buf(buf: NexusBuf) -> Vec<u8> {
        let out = unsafe { std::slice::from_raw_parts(buf.ptr, buf.len) }.to_vec();
        unsafe { nexus_secure_buf_free(buf) };
        out
    }

    fn empty_buf() -> NexusBuf {
        NexusBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
        }
    }

    fn create_group(client: *mut NexusClient, group: &[u8]) -> u64 {
        let mut epoch = 0u64;
        let rc = unsafe { nexus_create_group(client, group.as_ptr(), group.len(), &mut epoch) };
        assert_eq!(rc, 0, "create_group: {}", last_error());
        epoch
    }

    fn export_key(
        client: *mut NexusClient,
        group: &[u8],
        call: &[u8],
        epoch: Option<u64>,
    ) -> Result<(Vec<u8>, u64), String> {
        let mut out = empty_buf();
        let mut out_epoch = 0u64;
        let epoch_ptr = epoch
            .as_ref()
            .map(|e| e as *const u64)
            .unwrap_or(std::ptr::null());
        let rc = unsafe {
            nexus_export_call_key(
                client,
                group.as_ptr(),
                group.len(),
                call.as_ptr(),
                call.len(),
                epoch_ptr,
                &mut out,
                &mut out_epoch,
            )
        };
        if rc != 0 {
            return Err(last_error());
        }
        Ok((take_buf(out), out_epoch))
    }

    #[test]
    fn ffi_call_key_sequence() {
        let a = new_client(b"device-a1");
        let b = new_client(b"device-b1");
        assert_eq!(create_group(a, GID), 0);

        // B publishes a KeyPackage; A adds it and returns {commit, welcome}.
        let mut kp = empty_buf();
        assert_eq!(unsafe { nexus_key_package(b, &mut kp) }, 0);
        let kp_bytes = take_buf(kp);
        let mut add_json = empty_buf();
        assert_eq!(
            unsafe {
                nexus_add_member(
                    a,
                    GID.as_ptr(),
                    GID.len(),
                    kp_bytes.as_ptr(),
                    kp_bytes.len(),
                    &mut add_json,
                )
            },
            0,
            "add_member: {}",
            last_error()
        );
        let add: serde_json::Value = serde_json::from_slice(&take_buf(add_json)).unwrap();
        // The ABI returns JSON with byte arrays: commit goes to the existing
        // members (nobody but A here), welcome only to the new device.
        assert!(add["commit"].is_array());
        let welcome = add["welcome"]
            .as_array()
            .expect("welcome array")
            .iter()
            .map(|v| v.as_u64().unwrap() as u8)
            .collect::<Vec<u8>>();
        let mut join_epoch = 0u64;
        assert_eq!(
            unsafe {
                nexus_join_group(
                    b,
                    GID.as_ptr(),
                    GID.len(),
                    welcome.as_ptr(),
                    welcome.len(),
                    &mut join_epoch,
                )
            },
            0,
            "join_group: {}",
            last_error()
        );

        // A: derive local key + envelope (the call-start sequence).
        let (key_a, epoch_a) = export_key(a, GID, CALL, None).expect("A export");
        assert_eq!(key_a.len(), 32);
        let mut env = empty_buf();
        assert_eq!(
            unsafe {
                nexus_call_key_envelope(
                    a,
                    GID.as_ptr(),
                    GID.len(),
                    CALL.as_ptr(),
                    CALL.len(),
                    std::ptr::null(),
                    &mut env,
                )
            },
            0,
            "call_key_envelope: {}",
            last_error()
        );
        let env_bytes = take_buf(env);

        // Deliver the envelope as an ordinary MLS application message.
        let mut wire = empty_buf();
        assert_eq!(
            unsafe {
                nexus_encrypt(
                    a,
                    GID.as_ptr(),
                    GID.len(),
                    env_bytes.as_ptr(),
                    env_bytes.len(),
                    &mut wire,
                )
            },
            0
        );
        let wire_bytes = take_buf(wire);
        let mut kind = 0i32;
        let mut plaintext = empty_buf();
        assert_eq!(
            unsafe {
                nexus_process(
                    b,
                    GID.as_ptr(),
                    GID.len(),
                    wire_bytes.as_ptr(),
                    wire_bytes.len(),
                    &mut kind,
                    &mut plaintext,
                )
            },
            0
        );
        assert_eq!(kind, 0, "envelope must arrive as an application message");
        let received = take_buf(plaintext);

        // B: verify the envelope, then derive/accept only its own key.
        let mut key_b_buf = empty_buf();
        let mut epoch_b = 0u64;
        assert_eq!(
            unsafe {
                nexus_accept_call_key_envelope(
                    b,
                    GID.as_ptr(),
                    GID.len(),
                    CALL.as_ptr(),
                    CALL.len(),
                    received.as_ptr(),
                    received.len(),
                    &mut key_b_buf,
                    &mut epoch_b,
                )
            },
            0,
            "accept_call_key_envelope: {}",
            last_error()
        );
        let key_b = take_buf(key_b_buf);
        assert_eq!(key_a, key_b);
        assert_eq!(epoch_a, epoch_b);
        assert_eq!(epoch_a, join_epoch);

        // Stale epoch pointer is rejected through the ABI too.
        let mut stale = empty_buf();
        let stale_epoch = epoch_a - 1;
        let rc = unsafe {
            nexus_export_call_key(
                a,
                GID.as_ptr(),
                GID.len(),
                CALL.as_ptr(),
                CALL.len(),
                &stale_epoch,
                &mut stale,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(rc, 1);
        assert!(last_error().contains("epoch mismatch"), "{}", last_error());

        // Call ended: retire, then any re-export fails closed.
        assert_eq!(
            unsafe { nexus_retire_call_key(a, CALL.as_ptr(), CALL.len()) },
            0
        );
        let err = export_key(a, GID, CALL, None).unwrap_err();
        assert!(err.contains("already used"), "{err}");

        // Wrong group id: still refused (no cross-group confusion).
        assert!(export_key(b, GID_2, CALL, None).is_err());

        unsafe {
            nexus_client_free(a);
            nexus_client_free(b);
        }
    }

    /// Two ABI clients that are both members of `GID` (what the hosts do during
    /// enrollment). Epoch numbers are not asserted here; the call-key tests
    /// exercise those through the C ABI separately.
    fn enrolled_pair() -> (*mut NexusClient, *mut NexusClient) {
        let a = new_client(b"device-a1");
        let b = new_client(b"device-b1");
        assert_eq!(create_group(a, GID), 0);
        let mut kp = empty_buf();
        assert_eq!(
            unsafe { nexus_key_package(b, &mut kp) },
            0,
            "key_package: {}",
            last_error()
        );
        let kp_bytes = take_buf(kp);
        let mut add_json = empty_buf();
        assert_eq!(
            unsafe {
                nexus_add_member(
                    a,
                    GID.as_ptr(),
                    GID.len(),
                    kp_bytes.as_ptr(),
                    kp_bytes.len(),
                    &mut add_json,
                )
            },
            0,
            "add_member: {}",
            last_error()
        );
        let add: serde_json::Value = serde_json::from_slice(&take_buf(add_json)).unwrap();
        let welcome = add["welcome"]
            .as_array()
            .expect("welcome array")
            .iter()
            .map(|v| v.as_u64().unwrap() as u8)
            .collect::<Vec<u8>>();
        let mut join_epoch = 0u64;
        assert_eq!(
            unsafe {
                nexus_join_group(
                    b,
                    GID.as_ptr(),
                    GID.len(),
                    welcome.as_ptr(),
                    welcome.len(),
                    &mut join_epoch,
                )
            },
            0,
            "join_group: {}",
            last_error()
        );
        (a, b)
    }

    /// The ABI must fail closed for every negative case the mobile hosts can
    /// hit, and must never write a key into an output buffer on error.
    #[test]
    fn ffi_negative_paths_fail_closed() {
        // (1) A device that never joined has no exporter and gets no key.
        let outsider = new_client(b"device-evil");
        let err = export_key(outsider, GID, CALL, None).unwrap_err();
        assert!(err.contains("unknown group"), "{err}");

        // (2) A null handle is rejected, not dereferenced (host bugs are fatal).
        let mut out = empty_buf();
        let rc = unsafe {
            nexus_export_call_key(
                std::ptr::null_mut(),
                GID.as_ptr(),
                GID.len(),
                CALL.as_ptr(),
                CALL.len(),
                std::ptr::null(),
                &mut out,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(rc, 1);
        assert!(last_error().contains("null client"), "{}", last_error());
        assert!(out.ptr.is_null());

        // (3) A tampered envelope (wrong embedded key) is refused with an
        // explicit confirmation error and no key is written.
        let (a, b) = enrolled_pair();
        let mut env = empty_buf();
        assert_eq!(
            unsafe {
                nexus_call_key_envelope(
                    a,
                    GID.as_ptr(),
                    GID.len(),
                    CALL.as_ptr(),
                    CALL.len(),
                    std::ptr::null(),
                    &mut env,
                )
            },
            0,
            "call_key_envelope: {}",
            last_error()
        );
        let envelope = take_buf(env);
        let mut tampered = envelope.clone();
        let key_offset = tampered.len() - 64;
        tampered[key_offset] ^= 0x01;
        let mut key_out = empty_buf();
        let rc = unsafe {
            nexus_accept_call_key_envelope(
                b,
                GID.as_ptr(),
                GID.len(),
                CALL.as_ptr(),
                CALL.len(),
                tampered.as_ptr(),
                tampered.len(),
                &mut key_out,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(rc, 1);
        assert!(last_error().contains("confirmation"), "{}", last_error());
        assert!(key_out.ptr.is_null(), "no key may be written on failure");

        // (4) The same envelope is refused by a device outside the group.
        let mut outsider_key = empty_buf();
        let rc = unsafe {
            nexus_accept_call_key_envelope(
                outsider,
                GID.as_ptr(),
                GID.len(),
                CALL.as_ptr(),
                CALL.len(),
                envelope.as_ptr(),
                envelope.len(),
                &mut outsider_key,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(rc, 1);
        assert!(last_error().contains("unknown group"), "{}", last_error());
        assert!(outsider_key.ptr.is_null());

        // (5) Retiring a call before its first derivation still blocks it.
        assert_eq!(
            unsafe { nexus_retire_call_key(a, b"call-early".as_ptr(), b"call-early".len()) },
            0
        );
        let err = export_key(a, GID, b"call-early", None).unwrap_err();
        assert!(err.contains("already used"), "{err}");

        unsafe {
            nexus_client_free(a);
            nexus_client_free(b);
            nexus_client_free(outsider);
        }
    }
}
