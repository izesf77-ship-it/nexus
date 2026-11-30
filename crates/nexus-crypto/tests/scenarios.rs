//! POC B scenarios: 1:1, multi-device, recovery/abuse, attachments, FFI.

use nexus_crypto::attachment::{decrypt_file, encrypt_file};
use nexus_crypto::{Client, Processed};

const GID: &[u8] = b"chat-01J8Z9K3M4N5P6Q7R8S9T0V1W2";

fn pair() -> (Client, Client, nexus_crypto::AddMemberOutput) {
    let mut a = Client::new(b"device-a1").unwrap();
    let mut b = Client::new(b"device-b1").unwrap();
    a.create_group(GID).unwrap();
    let kp = b.key_package().unwrap();
    let add = a.add_member(GID, &kp).unwrap();
    b.join_group(GID, &add.welcome).unwrap();
    (a, b, add)
}

/// Scenario 1: A creates the group, B joins, both directions work.
#[test]
fn scenario_1_direct_chat() {
    let (mut a, mut b, add) = pair();
    assert_eq!(a.epoch(GID).unwrap(), 1);
    assert_eq!(b.epoch(GID).unwrap(), add.epoch);
    assert_eq!(a.members(GID).unwrap().len(), 2);

    let ciphertext = a.encrypt(GID, b"hello from A").unwrap();
    match b.process(GID, &ciphertext).unwrap() {
        Processed::Application(pt) => assert_eq!(pt, b"hello from A"),
        other => panic!("unexpected: {other:?}"),
    }

    let reply = b.encrypt(GID, b"hi from B").unwrap();
    match a.process(GID, &reply).unwrap() {
        Processed::Application(pt) => assert_eq!(pt, b"hi from B"),
        other => panic!("unexpected: {other:?}"),
    }
}

/// Scenario 2: B adds a second device; keys rotate; removal locks B2 out.
#[test]
fn scenario_2_multi_device_add_rotate_remove() {
    let (mut a, mut b1, _add) = pair();

    // B2 gets an identity and publishes a KeyPackage.
    let mut b2 = Client::new(b"device-b2").unwrap();
    let b2_kp = b2.key_package().unwrap();

    // A adds B2: Commit goes to B1, Welcome goes to B2.
    let add2 = a.add_member(GID, &b2_kp).unwrap();
    assert_eq!(add2.epoch, 2);
    match b1.process(GID, &add2.commit).unwrap() {
        Processed::Commit { epoch } => assert_eq!(epoch, 2),
        other => panic!("unexpected: {other:?}"),
    }
    let b2_epoch = b2.join_group(GID, &add2.welcome).unwrap();
    assert_eq!(b2_epoch, 2);
    assert_eq!(a.members(GID).unwrap().len(), 3);

    // All three devices can read A's message.
    let m = a.encrypt(GID, b"all devices").unwrap();
    for client in [&mut b1, &mut b2] {
        match client.process(GID, &m).unwrap() {
            Processed::Application(pt) => assert_eq!(pt, b"all devices"),
            other => panic!("unexpected: {other:?}"),
        }
    }

    // Key rotation by B1: commit is processed by A and B2.
    let rotate = b1.self_update(GID).unwrap();
    assert_eq!(b1.epoch(GID).unwrap(), 3);
    for client in [&mut a, &mut b2] {
        match client.process(GID, &rotate).unwrap() {
            Processed::Commit { epoch } => assert_eq!(epoch, 3),
            other => panic!("unexpected: {other:?}"),
        }
    }
    let after_rotate = b1.encrypt(GID, b"after rotation").unwrap();
    match a.process(GID, &after_rotate).unwrap() {
        Processed::Application(pt) => assert_eq!(pt, b"after rotation"),
        other => panic!("unexpected: {other:?}"),
    }

    // A removes B2.
    let b2_leaf = a
        .members(GID)
        .unwrap()
        .into_iter()
        .find(|m| m.identity == b"device-b2")
        .expect("B2 must be a member")
        .leaf_index;
    let remove = a.remove_member(GID, b2_leaf).unwrap();
    assert_eq!(a.epoch(GID).unwrap(), 4);
    match b1.process(GID, &remove).unwrap() {
        Processed::Commit { epoch } => assert_eq!(epoch, 4),
        other => panic!("unexpected: {other:?}"),
    }

    // B2 is still on epoch 3 and cannot read epoch-4 traffic.
    let secret = a.encrypt(GID, b"after removal").unwrap();
    assert!(
        b2.process(GID, &secret).is_err(),
        "removed device decrypted"
    );
    match b1.process(GID, &secret).unwrap() {
        Processed::Application(pt) => assert_eq!(pt, b"after removal"),
        other => panic!("unexpected: {other:?}"),
    }
}

/// Scenario 3: recovery, duplicates, reordering, stale epochs, lost state.
#[test]
fn scenario_3_recovery_and_abuse() {
    let (mut a, mut b, _add) = pair();

    // Duplicate delivery must not yield plaintext twice (generation reuse).
    let m1 = a.encrypt(GID, b"one").unwrap();
    let first = b.process(GID, &m1);
    assert!(matches!(first, Ok(Processed::Application(_))));
    assert!(b.process(GID, &m1).is_err(), "duplicate was accepted");

    // Out-of-order delivery: MLS keeps skipped keys, so m3 then m2 works.
    let m2 = a.encrypt(GID, b"two").unwrap();
    let m3 = a.encrypt(GID, b"three").unwrap();
    match b.process(GID, &m3).unwrap() {
        Processed::Application(pt) => assert_eq!(pt, b"three"),
        other => panic!("unexpected: {other:?}"),
    }
    match b.process(GID, &m2).unwrap() {
        Processed::Application(pt) => assert_eq!(pt, b"two"),
        other => panic!("unexpected: {other:?}"),
    }

    // A commit arrives after an epoch-N application message: the old message
    // is stale and must be rejected, not silently accepted.
    let stale = b.encrypt(GID, b"epoch-1 message").unwrap();
    let add_b2 = {
        let mut b2 = Client::new(b"device-b2").unwrap();
        let kp = b2.key_package().unwrap();
        a.add_member(GID, &kp).unwrap()
    };
    // a is now epoch 2; b is still epoch 1. The stale message was created at
    // epoch 1, so A (epoch 2) must reject it.
    assert!(a.process(GID, &stale).is_err(), "stale epoch accepted");
    // Deliver the commit, then the same message: still stale.
    match b.process(GID, &add_b2.commit).unwrap() {
        Processed::Commit { epoch } => assert_eq!(epoch, 2),
        other => panic!("unexpected: {other:?}"),
    }
    assert!(a.process(GID, &stale).is_err());

    // Lost local group state: a fresh client cannot decrypt old traffic.
    let fresh = Client::new(b"device-b1").unwrap();
    let mut fresh = fresh;
    assert!(fresh.process(GID, &stale).is_err());
    assert!(fresh.epoch(GID).is_err());

    // History policy: a device added later cannot read earlier messages.
    let mut late = Client::new(b"device-late").unwrap();
    let kp = late.key_package().unwrap();
    let add_late = a.add_member(GID, &kp).unwrap();
    late.join_group(GID, &add_late.welcome).unwrap();
    assert!(
        late.process(GID, &stale).is_err(),
        "new device must not decrypt history"
    );
}

/// Scenario 4: attachment key travels inside MLS, server sees only ciphertext.
#[test]
fn scenario_4_attachment() {
    let (mut a, mut b, _add) = pair();
    let file = b"NEXUS attachment payload, 2026";

    let enc = encrypt_file(file).unwrap();
    assert_ne!(&enc.ciphertext[..], &file[..]);
    let manifest = serde_json::to_vec(&enc.manifest()).unwrap();

    // The manifest is the MLS plaintext; transport only sees MLS ciphertext.
    let wire = a.encrypt(GID, &manifest).unwrap();
    let received = match b.process(GID, &wire).unwrap() {
        Processed::Application(pt) => pt,
        other => panic!("unexpected: {other:?}"),
    };
    let manifest: nexus_crypto::attachment::FileManifest =
        serde_json::from_slice(&received).unwrap();

    let key = decode_key(&manifest.key_b64);
    let nonce = decode_nonce(&manifest.nonce_b64);
    let sha = decode_sha(&manifest.sha256_hex);
    let decrypted = decrypt_file(&enc.ciphertext, &key, &nonce, &sha).unwrap();
    assert_eq!(decrypted, file);

    // Tampering is detected before decryption.
    let mut broken = enc.ciphertext.clone();
    broken[0] ^= 0xff;
    assert!(decrypt_file(&broken, &key, &nonce, &sha).is_err());
    // Wrong key is detected (sha passes, AEAD fails).
    let mut wrong = key;
    wrong[0] ^= 0xff;
    assert!(decrypt_file(&enc.ciphertext, &wrong, &nonce, &sha).is_err());
}

fn decode_key(b64: &str) -> [u8; 32] {
    let v = decode_b64(b64);
    v.try_into().unwrap()
}
fn decode_nonce(b64: &str) -> [u8; 12] {
    let v = decode_b64(b64);
    v.try_into().unwrap()
}
fn decode_sha(hex: &str) -> [u8; 32] {
    let v = hex::decode(hex).unwrap();
    v.try_into().unwrap()
}
fn decode_b64(s: &str) -> Vec<u8> {
    const A: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = Vec::new();
    let mut buf = 0u32;
    let mut bits = 0;
    for c in s.bytes() {
        let v = A.iter().position(|x| *x == c).expect("b64 char") as u32;
        buf = (buf << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buf >> bits) as u8);
            buf &= (1 << bits) - 1;
        }
    }
    out
}

/// FFI smoke test: opaque handle, buffers, no key export.
#[test]
fn ffi_smoke() {
    use nexus_crypto::ffi::*;
    let mut client: *mut NexusClient = std::ptr::null_mut();
    let identity = b"device-ffi";
    let rc = unsafe { nexus_client_new(identity.as_ptr(), identity.len(), &mut client) };
    assert_eq!(rc, 0);
    assert!(!client.is_null());

    let mut kp = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe { nexus_key_package(client, &mut kp) };
    assert_eq!(rc, 0);
    assert!(kp.len > 0);
    unsafe { nexus_buf_free(kp) };

    let mut epoch = 0u64;
    let gid = b"ffi-group";
    let rc = unsafe { nexus_create_group(client, gid.as_ptr(), gid.len(), &mut epoch) };
    assert_eq!(rc, 0);
    assert_eq!(epoch, 0);

    unsafe { nexus_client_free(client) };
}

/// Safety number is stable for the same group state and changes with membership.
#[test]
fn safety_number_changes_with_membership() {
    let (mut a, _b, _add) = pair();
    let before = a.safety_number(GID).unwrap();
    assert!(!before.is_empty());
    assert_eq!(before, a.safety_number(GID).unwrap());

    let mut b2 = Client::new(b"device-b2").unwrap();
    let kp = b2.key_package().unwrap();
    let mut a2 = a;
    a2.add_member(GID, &kp).unwrap();
    let after = a2.safety_number(GID).unwrap();
    assert_ne!(before, after);
}
