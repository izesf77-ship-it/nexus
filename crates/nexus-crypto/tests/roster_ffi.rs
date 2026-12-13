//! FFI roster contract (strict-roster task).
//!
//! `CryptoBridge.swift` turns an MLS group into real device identities through
//! `nexus_members_json`. That endpoint used to be read as `[String]` by the
//! Swift layer, which silently produced `[]` for a real roster and made a
//! confirmed group look empty. These tests pin the wire contract the strict
//! parser relies on, without changing it:
//!
//!  * a freshly created group (only its creator) -> exactly one leaf with the
//!    creator's real identity, on both roster endpoints;
//!  * two-member group -> both devices see the same leaves, the same
//!    identities, and `members_json` carries the raw identity bytes and the
//!    32-byte signature key;
//!  * a non-UTF-8 identity is preserved byte-for-byte by `nexus_members_json`
//!    (so the strict Swift parser can reject it) while `nexus_member_leaves_json`
//!    is lossy — that is exactly why the strict path must not use the latter;
//!  * FFI failures (unknown group, null client) are surfaced as errors, never as
//!    an empty roster.
//!
//! The JSON shapes here are a frozen mobile ABI: installed iOS/Android clients
//! parse them. Changing a field name, the identity encoding or the top-level
//! array shape breaks those devices.

use std::ffi::CStr;

use nexus_crypto::ffi::{
    nexus_add_member, nexus_buf_free, nexus_client_free, nexus_client_new, nexus_create_group,
    nexus_join_group, nexus_key_package, nexus_last_error, nexus_member_leaves_json,
    nexus_members_json, NexusBuf, NexusClient,
};
use nexus_crypto::MemberInfo;

const GID: &[u8] = b"roster-01J8Z9K3M4N5P6Q7R8S9T0V1W2";

/// Unit pin for the exact serialization `nexus_members_json` performs
/// (`serde_json::to_vec(&members)`): identity/signature_key are JSON number
/// arrays of raw bytes. If someone "improves" `MemberInfo` to base64 or a
/// lossy string, the Swift strict parser (and every installed client) breaks —
/// this test fails first, without needing a live MLS group.
#[test]
fn member_info_json_shape_is_the_frozen_wire_contract() {
    let info = MemberInfo {
        leaf_index: 7,
        identity: b"device-a1".to_vec(),
        signature_key: vec![0xab; 32],
    };
    let json = serde_json::to_value(&info).expect("MemberInfo serializes");
    assert_eq!(json["leaf_index"], serde_json::json!(7));
    assert_eq!(
        json["identity"],
        serde_json::json!([100, 101, 118, 105, 99, 101, 45, 97, 49]),
        "identity must stay a raw byte array, not a string/base64"
    );
    assert_eq!(json["signature_key"].as_array().map(Vec::len), Some(32));
    // No lossy conversion is possible on this path: non-UTF-8 bytes survive.
    let invalid = MemberInfo {
        leaf_index: 1,
        identity: vec![0xff, 0xfe],
        signature_key: vec![],
    };
    let json = serde_json::to_value(&invalid).expect("MemberInfo serializes");
    assert_eq!(json["identity"], serde_json::json!([255, 254]));
}

fn last_error() -> String {
    unsafe { CStr::from_ptr(nexus_last_error()) }
        .to_string_lossy()
        .into_owned()
}

fn empty_buf() -> NexusBuf {
    NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    }
}

fn take_buf(buf: NexusBuf) -> Vec<u8> {
    let out = unsafe { std::slice::from_raw_parts(buf.ptr, buf.len) }.to_vec();
    unsafe { nexus_buf_free(buf) };
    out
}

/// Owns an FFI handle and frees it, so a panic cannot leak the client.
struct TestClient(*mut NexusClient);

impl Drop for TestClient {
    fn drop(&mut self) {
        unsafe { nexus_client_free(self.0) }
    }
}

fn new_client(identity: &[u8]) -> TestClient {
    let mut out: *mut NexusClient = std::ptr::null_mut();
    let rc = unsafe { nexus_client_new(identity.as_ptr(), identity.len(), &mut out) };
    assert_eq!(rc, 0, "client_new: {}", last_error());
    assert!(!out.is_null(), "client_new returned a null handle");
    TestClient(out)
}

fn create_group(client: &TestClient, group_id: &[u8]) -> u64 {
    let mut epoch = 0u64;
    let rc = unsafe {
        nexus_create_group(
            client.0,
            group_id.as_ptr(),
            group_id.len(),
            &mut epoch,
        )
    };
    assert_eq!(rc, 0, "create_group: {}", last_error());
    epoch
}

fn key_package(client: &TestClient) -> Vec<u8> {
    let mut out = empty_buf();
    let rc = unsafe { nexus_key_package(client.0, &mut out) };
    assert_eq!(rc, 0, "key_package: {}", last_error());
    take_buf(out)
}

fn add_member(client: &TestClient, group_id: &[u8], key_package: &[u8]) -> serde_json::Value {
    let mut out = empty_buf();
    let rc = unsafe {
        nexus_add_member(
            client.0,
            group_id.as_ptr(),
            group_id.len(),
            key_package.as_ptr(),
            key_package.len(),
            &mut out,
        )
    };
    assert_eq!(rc, 0, "add_member: {}", last_error());
    serde_json::from_slice(&take_buf(out)).expect("add_member JSON")
}

fn join_group(client: &TestClient, group_id: &[u8], welcome: &[u8]) -> u64 {
    let mut epoch = 0u64;
    let rc = unsafe {
        nexus_join_group(
            client.0,
            group_id.as_ptr(),
            group_id.len(),
            welcome.as_ptr(),
            welcome.len(),
            &mut epoch,
        )
    };
    assert_eq!(rc, 0, "join_group: {}", last_error());
    epoch
}

fn members_json(client: &TestClient, group_id: &[u8]) -> serde_json::Value {
    let mut out = empty_buf();
    let rc = unsafe {
        nexus_members_json(
            client.0,
            group_id.as_ptr(),
            group_id.len(),
            &mut out,
        )
    };
    assert_eq!(rc, 0, "members_json: {}", last_error());
    serde_json::from_slice(&take_buf(out)).expect("members_json must be valid JSON")
}

fn member_leaves_json(client: &TestClient, group_id: &[u8]) -> serde_json::Value {
    let mut out = empty_buf();
    let rc = unsafe {
        nexus_member_leaves_json(
            client.0,
            group_id.as_ptr(),
            group_id.len(),
            &mut out,
        )
    };
    assert_eq!(rc, 0, "member_leaves_json: {}", last_error());
    serde_json::from_slice(&take_buf(out)).expect("member_leaves_json must be valid JSON")
}

/// Commit/Welcome payloads are byte arrays in the current ABI (the same
/// contract `crates/nexus-crypto/tests/call_keys.rs` pins for the mobile hosts).
fn payload_bytes(value: &serde_json::Value) -> Vec<u8> {
    json_byte_array(value)
}

fn json_byte_array(value: &serde_json::Value) -> Vec<u8> {
    let array = value
        .as_array()
        .unwrap_or_else(|| panic!("expected JSON byte array, got {value}"));
    array
        .iter()
        .map(|entry| {
            let number = entry
                .as_u64()
                .unwrap_or_else(|| panic!("byte is not a JSON integer: {entry}"));
            u8::try_from(number).unwrap_or_else(|_| panic!("byte out of range: {number}"))
        })
        .collect()
}

fn object_keys(row: &serde_json::Value) -> Vec<String> {
    row.as_object()
        .unwrap_or_else(|| panic!("expected roster object, got {row}"))
        .keys()
        .cloned()
        .collect::<Vec<_>>()
}

fn sorted_keys(row: &serde_json::Value) -> Vec<String> {
    let mut keys = object_keys(row);
    keys.sort();
    keys
}

fn leaf_index(row: &serde_json::Value) -> u32 {
    let leaf = row["leaf_index"]
        .as_u64()
        .unwrap_or_else(|| panic!("{} has no numeric leaf_index", row));
    u32::try_from(leaf).expect("leaf_index fits u32")
}

/// One row of `members_json`, decoded back into the exact raw identity bytes.
fn member_row(row: &serde_json::Value) -> (u32, Vec<u8>, Vec<u8>) {
    assert_eq!(
        sorted_keys(row),
        ["identity", "leaf_index", "signature_key"],
        "nexus_members_json object shape is a frozen wire contract"
    );
    let identity = json_byte_array(&row["identity"]);
    let signature_key = json_byte_array(&row["signature_key"]);
    assert_eq!(
        signature_key.len(),
        32,
        "Ed25519 signature key must be 32 raw bytes"
    );
    (leaf_index(row), identity, signature_key)
}

/// One row of `member_leaves_json`: identity is a lossy string, no signature key.
fn leaf_row(row: &serde_json::Value) -> (u32, String) {
    assert_eq!(
        sorted_keys(row),
        ["identity", "leaf_index"],
        "nexus_member_leaves_json object shape is a frozen wire contract"
    );
    let identity = row["identity"]
        .as_str()
        .unwrap_or_else(|| panic!("leaf identity must be a string: {row}"));
    (leaf_index(row), identity.to_owned())
}

#[test]
fn single_member_group_roster_contains_only_its_creator() {
    let a = new_client(b"device-roster-a1");
    create_group(&a, GID);

    // MLS always has at least the creator's leaf; a live group can never be
    // literally [] (removing the last member is not a valid commit). The []
    // JSON shape is still part of the contract and is covered by the Swift
    // parser test, because a strict reader must treat it as "no members", not
    // as a decode failure. Here the point is that a real (non-empty) roster is
    // reported as real identity data, which the old `[String]` cast lost.
    let members = members_json(&a, GID);
    let rows = members.as_array().expect("members_json array");
    assert_eq!(rows.len(), 1);
    let (leaf, identity, _) = member_row(&rows[0]);
    assert_eq!(leaf, 0);
    assert_eq!(identity, b"device-roster-a1");

    let leaves = member_leaves_json(&a, GID);
    let leaf_rows = leaves.as_array().expect("member_leaves_json array");
    assert_eq!(leaf_rows.len(), 1);
    assert_eq!(leaf_row(&leaf_rows[0]), (0, "device-roster-a1".to_owned()));
}

#[test]
fn two_member_roster_has_raw_identities_and_leaf_parity() {
    let a = new_client(b"device-roster-a1");
    let b = new_client(b"device-roster-b1");
    create_group(&a, GID);

    let kp = key_package(&b);
    let addition = add_member(&a, GID, &kp);
    assert!(addition["commit"].is_array(), "commit is a raw byte array");
    let welcome = payload_bytes(&addition["welcome"]);
    let joined_epoch = join_group(&b, GID, &welcome);
    assert_eq!(
        Some(joined_epoch),
        addition["epoch"].as_u64(),
        "both devices must enter the same epoch"
    );

    // Both members read the same roster: leaf index, identity string and raw
    // identity bytes. The strict Swift parser validates the bytes themselves.
    for (name, client) in [("a", &a), ("b", &b)] {
        let members = members_json(client, GID);
        let rows = members
            .as_array()
            .unwrap_or_else(|| panic!("{name}: members_json is not an array: {members}"));
        assert_eq!(rows.len(), 2, "{name}: both leaves must be present");

        let mut parsed = rows
            .iter()
            .map(member_row)
            .map(|(leaf, bytes, signature_key)| {
                let identity = String::from_utf8(bytes.clone())
                    .unwrap_or_else(|_| panic!("{name}: identity must be UTF-8 here"));
                (leaf, identity, bytes, signature_key)
            })
            .collect::<Vec<_>>();
        parsed.sort();
        assert_eq!(
            parsed
                .iter()
                .map(|(_, identity, _, _)| identity.as_str())
                .collect::<Vec<_>>(),
            ["device-roster-a1", "device-roster-b1"],
            "{name}: real identities, not an empty/lossy projection"
        );
        // Raw bytes are exactly the UTF-8 of the identity: lossless endpoint.
        for (_, identity, bytes, _) in &parsed {
            assert_eq!(bytes.as_slice(), identity.as_bytes());
        }
        let indexes = parsed.iter().map(|(leaf, _, _, _)| *leaf).collect::<Vec<_>>();
        assert_eq!(indexes, [0, 1], "{name}: distinct, ordered MLS leaves");

        // The leaf endpoint must describe the same leaves/identities. It only
        // adds leaf_index convenience; it is not a second source of truth.
        let leaves = member_leaves_json(client, GID);
        let mut legacy = leaves
            .as_array()
            .unwrap_or_else(|| panic!("{name}: member_leaves_json is not an array"))
            .iter()
            .map(leaf_row)
            .collect::<Vec<_>>();
        legacy.sort();
        assert_eq!(
            legacy,
            indexes
                .iter()
                .copied()
                .zip(parsed.iter().map(|(_, identity, _, _)| identity.clone()))
                .collect::<Vec<_>>(),
            "{name}: identity parity between the two roster endpoints"
        );
    }
}

#[test]
fn invalid_utf8_identity_is_preserved_by_members_json_and_lossy_in_leaves_json() {
    // A device identity is arbitrary credential bytes on the wire. The strict
    // Swift path must be able to see the actual bytes and reject them; the
    // legacy leaf endpoint cannot (from_utf8_lossy has already run).
    let identity = b"device-roster-\xff\xfe";
    let a = new_client(identity);
    create_group(&a, GID);

    let members = members_json(&a, GID);
    let rows = members.as_array().expect("members_json array");
    assert_eq!(rows.len(), 1);
    let (_, raw, _) = member_row(&rows[0]);
    assert_eq!(raw, identity, "identity bytes must pass through untouched");
    assert!(
        String::from_utf8(raw.clone()).is_err(),
        "test fixture must be invalid UTF-8"
    );

    let leaves = member_leaves_json(&a, GID);
    let leaf_rows = leaves.as_array().expect("member_leaves_json array");
    assert_eq!(leaf_rows.len(), 1);
    let (_, lossy) = leaf_row(&leaf_rows[0]);
    assert!(
        lossy.contains('\u{FFFD}'),
        "legacy endpoint is expected to be lossy; strict Swift path must not use it: {lossy:?}"
    );
}

#[test]
fn roster_reads_fail_with_an_error_instead_of_an_empty_roster() {
    let a = new_client(b"device-roster-a1");
    let missing_group = b"roster-group-that-does-not-exist";

    let mut out = empty_buf();
    let rc = unsafe {
        nexus_members_json(
            a.0,
            missing_group.as_ptr(),
            missing_group.len(),
            &mut out,
        )
    };
    assert_ne!(rc, 0, "unknown group must not look like an empty roster");
    assert!(
        last_error().contains("unknown group"),
        "unexpected error: {}",
        last_error()
    );

    let mut out = empty_buf();
    let rc = unsafe {
        nexus_member_leaves_json(
            a.0,
            missing_group.as_ptr(),
            missing_group.len(),
            &mut out,
        )
    };
    assert_ne!(rc, 0);
    assert!(last_error().contains("unknown group"));

    // A null handle is an error too, never a fabricated empty roster.
    let mut out = empty_buf();
    let rc = unsafe {
        nexus_members_json(
            std::ptr::null_mut(),
            GID.as_ptr(),
            GID.len(),
            &mut out,
        )
    };
    assert_ne!(rc, 0);
    assert!(last_error().contains("null client"));
}
