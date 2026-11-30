//! Persistent MLS state: restart, corruption, wrong key, rollback, rekey.

use nexus_crypto::{Client, Error, Processed};
use tempfile::TempDir;

const GID: &[u8] = b"persist-chat-01J8Z9K3M4N5P6Q7R8S9T0V1W2";

fn keys(seed: u8) -> [u8; 32] {
    [seed; 32]
}

fn setup_pair(dir: &TempDir) -> (Client, Client, std::path::PathBuf, std::path::PathBuf) {
    let a_path = dir.path().join("a.state");
    let b_path = dir.path().join("b.state");
    let mut a = Client::create(b"device-a", &a_path, &keys(1)).unwrap();
    let mut b = Client::create(b"device-b", &b_path, &keys(2)).unwrap();
    a.create_group(GID).unwrap();
    let add = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    b.join_group(GID, &add.welcome).unwrap();
    (a, b, a_path, b_path)
}

fn decrypt(client: &mut Client, message: &[u8]) -> Vec<u8> {
    match client.process(GID, message).unwrap() {
        Processed::Application(pt) => pt,
        other => panic!("unexpected: {other:?}"),
    }
}

#[test]
fn state_survives_restart_and_ratchet_continues() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (mut a, mut b, a_path, b_path) = setup_pair(&dir);

    let first = a.encrypt(GID, b"before restart").unwrap();
    assert_eq!(decrypt(&mut b, &first), b"before restart");

    drop(a);
    drop(b);

    let mut a = Client::open(b"device-a", &a_path, &keys(1)).unwrap();
    let mut b = Client::open(b"device-b", &b_path, &keys(2)).unwrap();
    assert_eq!(a.epoch(GID).unwrap(), 1);
    assert_eq!(b.epoch(GID).unwrap(), 1);

    // The receiving ratchet state survived: B can still decrypt A's next message.
    let second = a.encrypt(GID, b"after restart").unwrap();
    assert_eq!(decrypt(&mut b, &second), b"after restart");

    // And A can decrypt B's reply.
    let reply = b.encrypt(GID, b"reply after restart").unwrap();
    assert_eq!(decrypt(&mut a, &reply), b"reply after restart");
}

#[test]
fn wrong_key_is_rejected() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (a, _b, a_path, _) = setup_pair(&dir);
    drop(a);
    let err = Client::open(b"device-a", &a_path, &keys(9)).unwrap_err();
    assert!(matches!(err, Error::Storage(_)), "got {err:?}");
}

#[test]
fn corruption_is_detected() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (a, _b, a_path, _) = setup_pair(&dir);
    drop(a);

    let mut bytes = std::fs::read(&a_path).unwrap();
    let last = bytes.len() - 1;
    bytes[last] ^= 0x01;
    std::fs::write(&a_path, &bytes).unwrap();

    let err = Client::open(b"device-a", &a_path, &keys(1)).unwrap_err();
    assert!(matches!(err, Error::Storage(_)), "got {err:?}");
}

#[test]
fn truncation_is_detected() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (a, _b, a_path, _) = setup_pair(&dir);
    drop(a);

    let bytes = std::fs::read(&a_path).unwrap();
    std::fs::write(&a_path, &bytes[..20.min(bytes.len())]).unwrap();

    let err = Client::open(b"device-a", &a_path, &keys(1)).unwrap_err();
    assert!(matches!(err, Error::Storage(_)), "got {err:?}");
}

#[test]
fn unsupported_schema_version_is_rejected() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (a, _b, a_path, _) = setup_pair(&dir);
    drop(a);

    let mut bytes = std::fs::read(&a_path).unwrap();
    bytes[4..6].copy_from_slice(&99u16.to_be_bytes());
    std::fs::write(&a_path, &bytes).unwrap();

    let err = Client::open(b"device-a", &a_path, &keys(1)).unwrap_err();
    assert!(
        format!("{err}").contains("unsupported state schema version"),
        "got {err}"
    );
}

#[test]
fn foreign_identity_state_is_rejected() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (a, _b, a_path, _) = setup_pair(&dir);
    drop(a);
    let err = Client::open(b"device-other", &a_path, &keys(1)).unwrap_err();
    assert!(format!("{err}").contains("another device"), "got {err}");
}

#[test]
fn second_writer_is_rejected() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let a_path = dir.path().join("single.state");
    let _first = Client::create(b"device-a", &a_path, &keys(1)).unwrap();
    let err = Client::open(b"device-a", &a_path, &keys(1)).unwrap_err();
    assert!(format!("{err}").contains("already open"), "got {err}");
}

#[test]
fn rekey_preserves_state() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (mut a, _b, a_path, _) = setup_pair(&dir);
    let new_key = keys(7);
    a.rekey(&new_key).unwrap();
    drop(a);

    let err = Client::open(b"device-a", &a_path, &keys(1)).unwrap_err();
    assert!(matches!(err, Error::Storage(_)));

    let mut a = Client::open(b"device-a", &a_path, &new_key).unwrap();
    assert_eq!(a.epoch(GID).unwrap(), 1);
}

#[test]
fn many_operations_with_periodic_restarts() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (mut a, mut b, a_path, b_path) = setup_pair(&dir);

    for i in 0..40u32 {
        let msg = format!("message-{i}");
        let ct = a.encrypt(GID, msg.as_bytes()).unwrap();
        assert_eq!(decrypt(&mut b, &ct), msg.as_bytes());

        if i % 10 == 9 {
            drop(a);
            drop(b);
            a = Client::open(b"device-a", &a_path, &keys(1)).unwrap();
            b = Client::open(b"device-b", &b_path, &keys(2)).unwrap();
        }
    }
}

#[test]
fn missing_state_file_cannot_be_opened() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let path = dir.path().join("absent.state");
    let err = Client::open(b"device-a", &path, &keys(1)).unwrap_err();
    assert!(matches!(err, Error::Storage(_)), "got {err:?}");
}

#[cfg(feature = "test-faults")]
#[test]
fn failed_commit_rolls_back_encrypt() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (mut a, mut b, _a_path, _b_path) = setup_pair(&dir);
    let epoch_before = a.epoch(GID).unwrap();

    a.inject_commit_failure().unwrap();
    let err = a.encrypt(GID, b"must not be sent").unwrap_err();
    assert!(matches!(err, Error::Storage(_)), "got {err:?}");
    assert_eq!(a.epoch(GID).unwrap(), epoch_before);

    // The ratchet did not advance: the next message is valid and decryptable.
    let ok = a.encrypt(GID, b"after rollback").unwrap();
    assert_eq!(decrypt(&mut b, &ok), b"after rollback");
}

#[cfg(feature = "test-faults")]
#[test]
fn failed_commit_rolls_back_process_and_retry_succeeds() {
    let dir = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let (mut a, mut b, _a_path, _b_path) = setup_pair(&dir);
    let epoch_before = b.epoch(GID).unwrap();
    let ct = a.encrypt(GID, b"retry me").unwrap();

    b.inject_commit_failure().unwrap();
    let err = b.process(GID, &ct).unwrap_err();
    assert!(matches!(err, Error::Storage(_)), "got {err:?}");
    assert_eq!(b.epoch(GID).unwrap(), epoch_before);

    // Server would not have received an ACK; retry must succeed.
    assert_eq!(decrypt(&mut b, &ct), b"retry me");
}
