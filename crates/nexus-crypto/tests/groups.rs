//! Multi-user / multi-device MLS scenarios (Stage 3, Task 3).
//!
//! Network: A1, A2 (user A), B1 (user B), C1 (user C).

use nexus_crypto::{AddMemberOutput, Client, Error, Processed};
use tempfile::TempDir;

const GID: &[u8] = b"group-01J8Z9K3M4N5P6Q7R8S9T0V1W2";

fn tmpdir() -> TempDir {
    TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).unwrap()
}

fn add_device(
    adder: &mut Client,
    members: &mut [&mut Client],
    new: &mut Client,
) -> AddMemberOutput {
    let kp = new.key_package().unwrap();
    let out = adder.add_member(GID, &kp).unwrap();
    for member in members.iter_mut() {
        match member.process(GID, &out.commit).unwrap() {
            Processed::Commit { epoch } => assert_eq!(epoch, out.epoch),
            other => panic!("expected commit, got {other:?}"),
        }
    }
    let epoch = new.join_group(GID, &out.welcome).unwrap();
    assert_eq!(epoch, out.epoch);
    out
}

fn app(client: &mut Client, message: &[u8]) -> Vec<u8> {
    match client.process(GID, message).unwrap() {
        Processed::Application(pt) => pt,
        other => panic!("expected application, got {other:?}"),
    }
}

fn epoch(client: &mut Client) -> u64 {
    client.epoch(GID).unwrap()
}

/// Four devices of three users: A1, A2, B1, C1.
struct Network {
    a1: Client,
    a2: Client,
    b1: Client,
    c1: Client,
}

fn network() -> Network {
    let mut a1 = Client::new(b"device-a1").unwrap();
    let mut a2 = Client::new(b"device-a2").unwrap();
    let mut b1 = Client::new(b"device-b1").unwrap();
    let mut c1 = Client::new(b"device-c1").unwrap();

    a1.create_group(GID).unwrap();
    add_device(&mut a1, &mut [], &mut a2);
    add_device(&mut a1, &mut [&mut a2], &mut b1);
    add_device(&mut a1, &mut [&mut a2, &mut b1], &mut c1);
    assert_eq!(epoch(&mut a1), 3);
    Network { a1, a2, b1, c1 }
}

#[test]
fn group_formation_and_all_members_read_every_sender() {
    let mut n = network();
    assert!(!n.a1.safety_number(GID).unwrap().is_empty());
    assert!(!n.a2.safety_number(GID).unwrap().is_empty());
    assert!(!n.b1.safety_number(GID).unwrap().is_empty());
    assert!(!n.c1.safety_number(GID).unwrap().is_empty());
    assert_eq!(n.a1.members(GID).unwrap().len(), 4);

    // Each sender's message is readable by every other device (including the
    // sender's second device A2).
    let from_a1 = n.a1.encrypt(GID, b"from a1").unwrap();
    for reader in [&mut n.a2, &mut n.b1, &mut n.c1] {
        assert_eq!(app(reader, &from_a1), b"from a1");
    }
    let from_b1 = n.b1.encrypt(GID, b"from b1").unwrap();
    for reader in [&mut n.a1, &mut n.a2, &mut n.c1] {
        assert_eq!(app(reader, &from_b1), b"from b1");
    }
    let from_c1 = n.c1.encrypt(GID, b"from c1").unwrap();
    for reader in [&mut n.a1, &mut n.a2, &mut n.b1] {
        assert_eq!(app(reader, &from_c1), b"from c1");
    }
}

#[test]
fn simultaneous_sends_from_different_devices() {
    let mut n = network();
    let m1 = n.a1.encrypt(GID, b"a1 simultaneous").unwrap();
    let m2 = n.b1.encrypt(GID, b"b1 simultaneous").unwrap();
    let m3 = n.c1.encrypt(GID, b"c1 simultaneous").unwrap();

    for reader in [&mut n.a2, &mut n.b1] {
        assert_eq!(app(reader, &m1), b"a1 simultaneous");
    }
    assert_eq!(app(&mut n.a1, &m2), b"b1 simultaneous");
    assert_eq!(app(&mut n.a2, &m3), b"c1 simultaneous");
}

#[test]
fn removed_member_cannot_read_future_epochs() {
    let mut n = network();
    let c1_leaf =
        n.a1.members(GID)
            .unwrap()
            .into_iter()
            .find(|m| m.identity == b"device-c1")
            .unwrap()
            .leaf_index;
    let remove = n.a1.remove_member(GID, c1_leaf).unwrap();
    assert_eq!(epoch(&mut n.a1), 4);
    for member in [&mut n.a2, &mut n.b1] {
        match member.process(GID, &remove).unwrap() {
            Processed::Commit { epoch } => assert_eq!(epoch, 4),
            other => panic!("expected commit, got {other:?}"),
        }
    }
    // C1 processes the commit (learns it was removed), then cannot decrypt.
    let _ = n.c1.process(GID, &remove);
    let secret = n.a1.encrypt(GID, b"after removal").unwrap();
    assert!(
        n.c1.process(GID, &secret).is_err(),
        "removed device decrypted"
    );
    assert_eq!(app(&mut n.b1, &secret), b"after removal");
}

#[test]
fn self_update_rotates_keys_for_everyone() {
    let mut n = network();
    let commit = n.b1.self_update(GID).unwrap();
    assert_eq!(epoch(&mut n.b1), 4);
    for member in [&mut n.a1, &mut n.a2, &mut n.c1] {
        match member.process(GID, &commit).unwrap() {
            Processed::Commit { epoch } => assert_eq!(epoch, 4),
            other => panic!("expected commit, got {other:?}"),
        }
    }
    let msg = n.b1.encrypt(GID, b"post update").unwrap();
    assert_eq!(app(&mut n.a2, &msg), b"post update");
}

#[test]
fn duplicate_delivery_is_rejected() {
    let mut n = network();
    let msg = n.a1.encrypt(GID, b"once").unwrap();
    assert_eq!(app(&mut n.b1, &msg), b"once");
    assert!(n.b1.process(GID, &msg).is_err(), "duplicate accepted");
}

#[test]
fn commit_must_arrive_before_new_epoch_message() {
    let mut n = network();
    let mut d1 = Client::new(b"device-d1").unwrap();
    let kp = d1.key_package().unwrap();
    let add = n.a1.add_member(GID, &kp).unwrap();
    let msg = n.a1.encrypt(GID, b"epoch 4 message").unwrap();

    // Wrong order: message first. B1 is still on epoch 3 and must reject it.
    assert!(n.b1.process(GID, &msg).is_err());
    // Commit arrives, then the message is readable.
    n.b1.process(GID, &add.commit).unwrap();
    assert_eq!(app(&mut n.b1, &msg), b"epoch 4 message");
}

#[test]
fn lost_commit_is_recovered_by_redelivery() {
    let mut n = network();
    let mut d1 = Client::new(b"device-d1").unwrap();
    let kp = d1.key_package().unwrap();
    let add = n.a1.add_member(GID, &kp).unwrap();
    let msg = n.a1.encrypt(GID, b"after lost commit").unwrap();

    // B1 missed the commit entirely.
    assert!(n.b1.process(GID, &msg).is_err());
    // Redelivery of the commit (at-least-once) fixes the state.
    n.b1.process(GID, &add.commit).unwrap();
    assert_eq!(app(&mut n.b1, &msg), b"after lost commit");
}

#[test]
fn corrupted_application_message_is_rejected() {
    let mut n = network();
    let mut msg = n.a1.encrypt(GID, b"tamper me").unwrap();
    let last = msg.len() - 1;
    msg[last] ^= 0xff;
    assert!(n.b1.process(GID, &msg).is_err());
    // The group still works afterwards.
    let ok = n.a1.encrypt(GID, b"still alive").unwrap();
    assert_eq!(app(&mut n.b1, &ok), b"still alive");
}

#[test]
fn duplicate_add_is_rejected_without_advancing_epoch_or_roster() {
    let mut n = network();
    let epoch_before = epoch(&mut n.a1);
    let roster_before = n.a1.members(GID).unwrap().len();

    // B1 already has a leaf. A fresh KeyPackage still carries the same
    // signature key, so MLS must reject the second Add rather than silently
    // issuing two leaves for one device.
    let kp = n.b1.key_package().unwrap();
    let err = n.a1.add_member(GID, &kp).unwrap_err();
    let text = format!("{err:?}");
    assert!(
        text.contains("DuplicateSignatureKey"),
        "unexpected error: {text}"
    );

    // A failed Add must not advance the epoch or mutate the roster.
    assert_eq!(epoch(&mut n.a1), epoch_before);
    assert_eq!(n.a1.members(GID).unwrap().len(), roster_before);
    let msg = n.a1.encrypt(GID, b"after duplicate").unwrap();
    assert_eq!(app(&mut n.b1, &msg), b"after duplicate");
}

#[test]
fn corrupted_key_package_is_rejected() {
    let mut n = network();
    let mut d1 = Client::new(b"device-d1").unwrap();
    let mut kp = d1.key_package().unwrap();
    let last = kp.len() - 1;
    kp[last] ^= 0xff;
    assert!(n.a1.add_member(GID, &kp).is_err());
    assert_eq!(epoch(&mut n.a1), 3);
}

#[test]
fn concurrent_commits_conflict_and_require_serialization() {
    let mut n = network();
    // Both A1 and B1 create a commit from epoch 3.
    let commit_a = n.a1.self_update(GID).unwrap();
    let commit_b = n.b1.self_update(GID).unwrap();

    // A1's commit wins for A2; B1's commit is now stale.
    n.a2.process(GID, &commit_a).unwrap();
    assert!(
        n.a2.process(GID, &commit_b).is_err(),
        "conflicting commit accepted"
    );

    // B1 merged its own commit, so the group has forked. The divergence is
    // detected: the winning commit no longer applies to B1.
    assert!(
        n.b1.process(GID, &commit_a).is_err(),
        "forked group state silently accepted the other commit"
    );

    // Recovery requires removing the diverged device and re-adding a fresh
    // device identity (the server must serialize commits to avoid this).
    let b1_leaf =
        n.a1.members(GID)
            .unwrap()
            .into_iter()
            .find(|m| m.identity == b"device-b1")
            .unwrap()
            .leaf_index;
    let remove = n.a1.remove_member(GID, b1_leaf).unwrap();
    n.a2.process(GID, &remove).unwrap();

    let mut b1_new = Client::new(b"device-b1").unwrap();
    let add =
        n.a1.add_member(GID, &b1_new.key_package().unwrap())
            .unwrap();
    n.a2.process(GID, &add.commit).unwrap();
    b1_new.join_group(GID, &add.welcome).unwrap();

    let msg = n.a1.encrypt(GID, b"after conflict recovery").unwrap();
    assert_eq!(app(&mut b1_new, &msg), b"after conflict recovery");
}

/// Fork repair for a direct chat: B created its own group for the same chat id
/// before the creator's Welcome arrived. Joining the creator's Welcome must
/// replace B's parallel group instead of failing with `GroupAlreadyExists`;
/// otherwise both devices stay in different epoch-1 groups forever.
#[test]
fn fork_repair_join_replaces_existing_group() {
    // A (creator) builds the canonical group and adds B: commit + Welcome.
    let mut a = Client::new(b"fork-creator").unwrap();
    let mut b = Client::new(b"fork-joiner").unwrap();
    a.create_group(GID).unwrap();
    let add_b = a.add_member(GID, &b.key_package().unwrap()).unwrap();
    let from_a = a.encrypt(GID, b"from creator").unwrap();
    let from_a_after = a.encrypt(GID, b"creator still canonical").unwrap();

    // B, not having processed A's Welcome yet, creates its own group for the
    // same chat id and adds A. Both groups are at the same epoch.
    b.create_group(GID).unwrap();
    let fork = b.add_member(GID, &a.key_package().unwrap()).unwrap();
    assert_eq!(epoch(&mut b), add_b.epoch);
    assert!(
        a.process(GID, &fork.commit).is_err(),
        "the creator must reject the peer's parallel-group commit"
    );
    assert_eq!(
        epoch(&mut a),
        add_b.epoch,
        "rejecting the fork commit must not move the creator's epoch"
    );

    // A Welcome addressed to another device must not disturb the local group
    // (the failed join is rolled back).
    let mut c = Client::new(b"fork-other-creator").unwrap();
    let mut d = Client::new(b"fork-other-joiner").unwrap();
    c.create_group(GID).unwrap();
    let add_d = c.add_member(GID, &d.key_package().unwrap()).unwrap();
    assert!(
        b.join_group(GID, &add_d.welcome).is_err(),
        "a Welcome for another device must not join"
    );
    assert_eq!(
        epoch(&mut b),
        add_b.epoch,
        "failed join keeps the old group"
    );

    // Fork repair: the creator's Welcome replaces B's local group.
    let repaired_epoch = b.join_group(GID, &add_b.welcome).unwrap();
    assert_eq!(repaired_epoch, add_b.epoch);

    // The canonical group's applications now decrypt on B, and B's new
    // messages are readable by the creator.
    assert_eq!(app(&mut b, &from_a), b"from creator");
    assert_eq!(app(&mut b, &from_a_after), b"creator still canonical");
    let from_b = b.encrypt(GID, b"after repair").unwrap();
    assert_eq!(app(&mut a, &from_b), b"after repair");

    // The abandoned fork commit does not apply to the canonical group; the
    // failed process must leave the repaired group usable.
    assert!(b.process(GID, &fork.commit).is_err());
    let still_usable = b.encrypt(GID, b"still usable").unwrap();
    assert_eq!(app(&mut a, &still_usable), b"still usable");
}

#[test]
fn restart_preserves_multi_device_state() {
    let dir = tmpdir();
    let a1_path = dir.path().join("a1.state");
    let b1_path = dir.path().join("b1.state");
    let a1_key = [11u8; 32];
    let b1_key = [22u8; 32];

    let mut a1 = Client::create(b"device-a1", &a1_path, &a1_key).unwrap();
    let mut a2 = Client::new(b"device-a2").unwrap();
    let mut b1 = Client::create(b"device-b1", &b1_path, &b1_key).unwrap();
    a1.create_group(GID).unwrap();
    let add_a2 = a1.add_member(GID, &a2.key_package().unwrap()).unwrap();
    a2.join_group(GID, &add_a2.welcome).unwrap();
    let add_b1 = a1.add_member(GID, &b1.key_package().unwrap()).unwrap();
    a2.process(GID, &add_b1.commit).unwrap();
    b1.join_group(GID, &add_b1.welcome).unwrap();

    let m = a1.encrypt(GID, b"before restart").unwrap();
    assert_eq!(app(&mut b1, &m), b"before restart");
    drop(a1);
    drop(b1);

    let mut a1 = Client::open(b"device-a1", &a1_path, &a1_key).unwrap();
    let mut b1 = Client::open(b"device-b1", &b1_path, &b1_key).unwrap();
    assert_eq!(epoch(&mut a1), 2);
    let m2 = b1.encrypt(GID, b"after restart").unwrap();
    assert_eq!(app(&mut a1, &m2), b"after restart");
}

#[test]
fn lost_local_state_can_only_be_recovered_by_rejoin() {
    let dir = tmpdir();
    let c1_path = dir.path().join("c1.state");
    let mut n = network();
    let mut c1 = Client::create(b"device-c1", &c1_path, &[33u8; 32]).unwrap();
    // c1 was not in the network; add it properly to have persisted state.
    let kp = c1.key_package().unwrap();
    let add = n.a1.add_member(GID, &kp).unwrap();
    for member in [&mut n.a2, &mut n.b1] {
        member.process(GID, &add.commit).unwrap();
    }
    c1.join_group(GID, &add.welcome).unwrap();
    let msg = n.a1.encrypt(GID, b"before loss").unwrap();
    assert_eq!(app(&mut c1, &msg), b"before loss");

    drop(c1);
    std::fs::remove_file(&c1_path).unwrap();
    let err = match Client::open(b"device-c1", &c1_path, &[33u8; 32]) {
        Ok(_) => panic!("state should be gone"),
        Err(e) => e,
    };
    assert!(matches!(err, Error::Storage(_)));

    // Recovery: remove the old leaf and re-add the device with a fresh identity.
    let old_leaf =
        n.a1.members(GID)
            .unwrap()
            .into_iter()
            .find(|m| m.identity == b"device-c1")
            .unwrap()
            .leaf_index;
    let remove = n.a1.remove_member(GID, old_leaf).unwrap();
    n.a2.process(GID, &remove).unwrap();
    n.b1.process(GID, &remove).unwrap();

    let mut c1_new = Client::new(b"device-c1").unwrap();
    let add_new =
        n.a1.add_member(GID, &c1_new.key_package().unwrap())
            .unwrap();
    n.a2.process(GID, &add_new.commit).unwrap();
    n.b1.process(GID, &add_new.commit).unwrap();
    c1_new.join_group(GID, &add_new.welcome).unwrap();

    let secret = n.a1.encrypt(GID, b"after rejoin").unwrap();
    assert_eq!(app(&mut c1_new, &secret), b"after rejoin");
    // The old history stays unreadable for the new device.
    assert!(c1_new.process(GID, &msg).is_err());
}
