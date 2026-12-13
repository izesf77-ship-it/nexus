//! Independent stage-13 QA probe for the MLS roster C ABI.
//!
//! It calls `nexus_members_json` and `nexus_member_leaves_json` exactly as the
//! Swift `CryptoBridge` (and the Kotlin bindings) do, with a real two-member MLS
//! group, and records the raw JSON shape. The stage-13 defect was:
//!
//!   nexus_members_json  -> [{leaf_index, identity:[byte...], signature_key:[...]}]
//!   Swift members()     -> JSONSerialization ... as? [String]  -> nil -> []
//!
//! so the Swift roster silently looked empty ("no group" / "peer not confirmed")
//! even though the MLS group had both devices. `nexus_member_leaves_json`
//! returned string identities and worked, i.e. the two roster APIs disagreed in
//! shape and the strict/error information was lost at the bridge.
//!
//! The probe never edits product code; it only prints machine-readable evidence
//! to stdout and (optionally) to the path in STAGE13_PROBE_OUT.

use serde_json::{json, Value};
use std::ffi::CStr;
use std::ptr;

use nexus_crypto::ffi::{
    nexus_add_member, nexus_buf_free, nexus_client_free, nexus_client_new, nexus_create_group,
    nexus_epoch, nexus_join_group, nexus_key_package, nexus_last_error, nexus_member_leaves_json,
    nexus_members_json, nexus_remove_member, NexusBuf, NexusClient,
};

const GID: &[u8] = b"chat-stage13";

fn last_error() -> String {
    unsafe {
        let p = nexus_last_error();
        if p.is_null() {
            return String::new();
        }
        // The ABI returns an owned CString pointer; the probe leaks it on
        // purpose (single-shot process) to avoid an invented free function.
        CStr::from_ptr(p).to_string_lossy().into_owned()
    }
}

fn empty_buf() -> NexusBuf {
    NexusBuf {
        ptr: ptr::null_mut(),
        len: 0,
    }
}

fn new_client(identity: &[u8]) -> *mut NexusClient {
    let mut client: *mut NexusClient = ptr::null_mut();
    let rc = unsafe { nexus_client_new(identity.as_ptr(), identity.len(), &mut client) };
    assert_eq!(rc, 0, "client_new({:?}): {}", identity, last_error());
    client
}

/// Calls a roster ABI function and returns (rc, raw JSON string, error string).
unsafe fn roster_call(
    f: unsafe extern "C" fn(*mut NexusClient, *const u8, usize, *mut NexusBuf) -> i32,
    client: *mut NexusClient,
) -> (i32, Option<String>, String) {
    let mut buf = empty_buf();
    let rc = f(client, GID.as_ptr(), GID.len(), &mut buf);
    if rc != 0 {
        return (rc, None, last_error());
    }
    if buf.ptr.is_null() {
        return (rc, Some(String::new()), last_error());
    }
    let bytes = std::slice::from_raw_parts(buf.ptr, buf.len).to_vec();
    nexus_buf_free(buf);
    (rc, Some(String::from_utf8_lossy(&bytes).into_owned()), String::new())
}

fn members(client: *mut NexusClient) -> (i32, Option<Value>, String) {
    let (rc, raw, err) = unsafe { roster_call(nexus_members_json, client) };
    let parsed = raw.and_then(|r| serde_json::from_str::<Value>(&r).ok());
    (rc, parsed, err)
}

fn leaves(client: *mut NexusClient) -> (i32, Option<Value>, String) {
    let (rc, raw, err) = unsafe { roster_call(nexus_member_leaves_json, client) };
    let parsed = raw.and_then(|r| serde_json::from_str::<Value>(&r).ok());
    (rc, parsed, err)
}

/// What the Swift bridge did at the buggy HEAD: `JSONSerialization ... as? [String]`.
/// Returns Some(array) only when every element is a JSON string.
fn swift_string_array_cast(value: &Value) -> Option<Vec<String>> {
    let arr = value.as_array()?;
    let mut out = Vec::new();
    for item in arr {
        out.push(item.as_str()?.to_string());
    }
    Some(out)
}

/// The shape Swift's memberLeaves() expects: array of {leaf_index, identity}.
fn leaf_identity_set(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|row| row.get("identity").and_then(|v| v.as_str()).map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

fn describe(value: &Value) -> Value {
    match value.as_array() {
        None => json!({"json_type": "not-array"}),
        Some(arr) => {
            let element_types: Vec<String> = arr
                .iter()
                .map(|e| {
                    if e.is_string() {
                        "string".to_string()
                    } else if e.is_object() {
                        "object".to_string()
                    } else if e.is_number() {
                        "number".to_string()
                    } else if e.is_array() {
                        "array".to_string()
                    } else {
                        "other".to_string()
                    }
                })
                .collect();
            let mut identity_repr = Vec::new();
            for e in arr.iter().take(4) {
                match e.get("identity") {
                    Some(Value::Array(bytes)) => identity_repr.push(json!({
                        "encoding": "byte-array",
                        "len": bytes.len(),
                        "sample": bytes.iter().take(8).collect::<Vec<_>>(),
                    })),
                    Some(Value::String(s)) => identity_repr.push(json!({
                        "encoding": "string",
                        "len": s.len(),
                        "sample": s.chars().take(24).collect::<String>(),
                    })),
                    _ => identity_repr.push(json!({"encoding": "missing"})),
                }
            }
            json!({
                "json_type": "array",
                "length": arr.len(),
                "element_types": element_types,
                "identity_encoding": identity_repr,
            })
        }
    }
}

fn identities_from_byte_members(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|row| {
                    row.get("identity").and_then(|v| {
                        v.as_array().map(|bytes| {
                            let raw: Vec<u8> = bytes
                                .iter()
                                .filter_map(|b| b.as_u64().map(|n| n as u8))
                                .collect();
                            String::from_utf8_lossy(&raw).into_owned()
                        })
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

fn sorted(mut v: Vec<String>) -> Vec<String> {
    v.sort();
    v
}

fn main() {
    let mut cases = serde_json::Map::new();

    // --- Case 1: no group at all (a strict roster call must be an error, not
    // an empty array: "empty" roster and "question failed" must differ). -----
    let solo = new_client(b"stage13-solo-device");
    let (rc, value, err) = members(solo);
    cases.insert(
        "no_group_members".into(),
        json!({
            "rc": rc,
            "error": err,
            "parsed": value,
            "raw_is_empty_array": value.as_ref().map(|v| v.as_array().map(|a| a.is_empty()).unwrap_or(false)),
        }),
    );
    let (rc, value, err) = leaves(solo);
    cases.insert(
        "no_group_leaves".into(),
        json!({"rc": rc, "error": err, "parsed": value}),
    );
    unsafe { nexus_client_free(solo) };

    // --- Case 2: a real group created by A; one member (A itself). ----------
    let a = new_client(b"stage13-alice-device");
    let mut epoch = 0u64;
    let rc = unsafe { nexus_create_group(a, GID.as_ptr(), GID.len(), &mut epoch) };
    assert_eq!(rc, 0, "create_group: {}", last_error());
    let (m_rc, m_val, m_err) = members(a);
    let (l_rc, l_val, l_err) = leaves(a);
    let single_parity = {
        let mb = identities_from_byte_members(m_val.as_ref().unwrap_or(&Value::Null));
        let lb = leaf_identity_set(l_val.as_ref().unwrap_or(&Value::Null));
        json!({"members": sorted(mb.clone()), "leaves": sorted(lb.clone()), "equal": sorted(mb) == sorted(lb)})
    };
    cases.insert(
        "single_member_group".into(),
        json!({
            "epoch": epoch,
            "members_json": {"rc": m_rc, "error": m_err, "shape": m_val.as_ref().map(describe)},
            "leaves_json": {"rc": l_rc, "error": l_err, "shape": l_val.as_ref().map(describe)},
            "parity": single_parity,
        }),
    );

    // --- Case 3: real two-member group (A adds B; both see the roster). -----
    let b = new_client(b"stage13-bob-device");
    let mut kp = empty_buf();
    assert_eq!(
        unsafe { nexus_key_package(b, &mut kp) },
        0,
        "key_package: {}",
        last_error()
    );
    assert!(!kp.ptr.is_null());
    let kp_bytes = unsafe { std::slice::from_raw_parts(kp.ptr, kp.len).to_vec() };
    unsafe { nexus_buf_free(kp) };

    let mut add_json = empty_buf();
    let rc = unsafe {
        nexus_add_member(
            a,
            GID.as_ptr(),
            GID.len(),
            kp_bytes.as_ptr(),
            kp_bytes.len(),
            &mut add_json,
        )
    };
    assert_eq!(rc, 0, "add_member: {}", last_error());
    let add_bytes = unsafe { std::slice::from_raw_parts(add_json.ptr, add_json.len).to_vec() };
    unsafe { nexus_buf_free(add_json) };
    let add: Value = serde_json::from_slice(&add_bytes).expect("add_member JSON");
    let welcome: Vec<u8> = add["welcome"]
        .as_array()
        .expect("welcome array")
        .iter()
        .map(|v| v.as_u64().expect("byte") as u8)
        .collect();

    let mut join_epoch = 0u64;
    let rc = unsafe {
        nexus_join_group(
            b,
            GID.as_ptr(),
            GID.len(),
            welcome.as_ptr(),
            welcome.len(),
            &mut join_epoch,
        )
    };
    assert_eq!(rc, 0, "join_group: {}", last_error());

    for (name, client, expected_epoch) in [("a", a, 1u64), ("b", b, 1u64)] {
        let mut ep = 0u64;
        let erc = unsafe { nexus_epoch(client, GID.as_ptr(), GID.len(), &mut ep) };
        let (m_rc, m_val, m_err) = members(client);
        let (l_rc, l_val, l_err) = leaves(client);
        let mv = m_val.clone().unwrap_or(Value::Null);
        let lv = l_val.clone().unwrap_or(Value::Null);
        let mb = sorted(identities_from_byte_members(&mv));
        let lb = sorted(leaf_identity_set(&lv));
        cases.insert(
            format!("real_group_{name}"),
            json!({
                "epoch": {"rc": erc, "value": ep, "expected": expected_epoch},
                "members_json": {
                    "rc": m_rc,
                    "error": m_err,
                    "shape": describe(&mv),
                    "swift_string_array_cast": swift_string_array_cast(&mv),
                    "identities": mb,
                },
                "leaves_json": {
                    "rc": l_rc,
                    "error": l_err,
                    "shape": describe(&lv),
                    "identities": lb,
                },
                "parity": {
                    "members_identities": mb,
                    "leaves_identities": lb,
                    "equal": mb == lb,
                },
            }),
        );
    }

    // --- Case 4: remove B, roster shrinks; parity after the commit. ---------
    // B's leaf in A's roster (identified from A's real-group members output).
    let (_, m_val, _) = members(a);
    let b_leaf = m_val
        .as_ref()
        .and_then(|v| v.as_array())
        .and_then(|arr| {
            arr.iter()
                .find(|row| {
                    row.get("identity")
                        .and_then(|i| i.as_array())
                        .map(|bytes| {
                            let raw: Vec<u8> =
                                bytes.iter().filter_map(|x| x.as_u64().map(|n| n as u8)).collect();
                            raw == b"stage13-bob-device"
                        })
                        .unwrap_or(false)
                })
                .and_then(|row| row.get("leaf_index"))
                .and_then(|v| v.as_u64())
        })
        .expect("B leaf index in A roster");
    let mut commit = empty_buf();
    let rc = unsafe {
        nexus_remove_member(a, GID.as_ptr(), GID.len(), b_leaf as u32, &mut commit)
    };
    let remove_ok = rc == 0;
    if remove_ok {
        unsafe { nexus_buf_free(commit) };
    }
    let (m_rc, m_val, m_err) = members(a);
    let (l_rc, l_val, l_err) = leaves(a);
    let mv = m_val.unwrap_or(Value::Null);
    let lv = l_val.unwrap_or(Value::Null);
    let mb = sorted(identities_from_byte_members(&mv));
    let lb = sorted(leaf_identity_set(&lv));
    cases.insert(
        "after_remove_parity".into(),
        json!({
            "remove_rc": rc,
            "remove_error": last_error(),
            "members_json": {"rc": m_rc, "error": m_err, "shape": describe(&mv)},
            "leaves_json": {"rc": l_rc, "error": l_err, "shape": describe(&lv)},
            "parity": {"members_identities": mb, "leaves_identities": lb, "equal": mb == lb},
        }),
    );

    // --- Case 5: non-UTF-8 device identity. The strict bridge must not
    // silently lossy-convert it to "\u{FFFD}\u{FFFD}": that would make two
    // different devices look like the same string to the UI/roster code. -----
    let bad_identity: &[u8] = &[0x66, 0xFF, 0xFE, 0x67]; // "f<invalid><invalid>g"
    let bad = new_client(bad_identity);
    let bad_gid: &[u8] = b"chat-utf8";
    let mut bad_epoch = 0u64;
    let rc = unsafe { nexus_create_group(bad, bad_gid.as_ptr(), bad_gid.len(), &mut bad_epoch) };
    assert_eq!(rc, 0, "bad create_group: {}", last_error());
    let mut mbuf = empty_buf();
    let m_rc = unsafe { nexus_members_json(bad, bad_gid.as_ptr(), bad_gid.len(), &mut mbuf) };
    let mut members_bytes = Vec::new();
    if m_rc == 0 && !mbuf.ptr.is_null() {
        members_bytes = unsafe { std::slice::from_raw_parts(mbuf.ptr, mbuf.len).to_vec() };
        unsafe { nexus_buf_free(mbuf) };
    }
    let raw_members_json = String::from_utf8_lossy(&members_bytes).into_owned();
    let raw_identity_bytes: Vec<u8> = serde_json::from_slice::<Value>(&members_bytes)
        .ok()
        .and_then(|v| {
            v.as_array()
                .and_then(|a| a.first())
                .and_then(|r| r.get("identity"))
                .and_then(|i| i.as_array())
                .map(|bytes| bytes.iter().filter_map(|x| x.as_u64().map(|n| n as u8)).collect())
        })
        .unwrap_or_default();
    let mut lbuf = empty_buf();
    let l_rc = unsafe { nexus_member_leaves_json(bad, bad_gid.as_ptr(), bad_gid.len(), &mut lbuf) };
    let mut leaves_bytes = Vec::new();
    if l_rc == 0 && !lbuf.ptr.is_null() {
        leaves_bytes = unsafe { std::slice::from_raw_parts(lbuf.ptr, lbuf.len).to_vec() };
        unsafe { nexus_buf_free(lbuf) };
    }
    let raw_leaves_json = String::from_utf8_lossy(&leaves_bytes).into_owned();
    let lossy_identity = serde_json::from_slice::<Value>(&leaves_bytes)
        .ok()
        .and_then(|v| v.as_array().and_then(|a| a.first().cloned()))
        .and_then(|r| r.get("identity").and_then(|i| i.as_str()).map(str::to_string));
    cases.insert(
        "non_utf8_identity".into(),
        json!({
            "identity_bytes_hex": bad_identity.iter().map(|b| format!("{b:02x}")).collect::<Vec<_>>(),
            "members_json": {"rc": m_rc, "raw": raw_members_json, "identity_bytes": raw_identity_bytes},
            "leaves_json": {"rc": l_rc, "raw": raw_leaves_json, "identity_string": lossy_identity},
            "lossy_conversion": lossy_identity
                .as_deref()
                .map(|s| s != String::from_utf8_lossy(bad_identity))
                .unwrap_or(false),
            "valid_utf8": std::str::from_utf8(bad_identity).is_ok(),
        }),
    );
    unsafe { nexus_client_free(bad) };

    // --- Case 6: FFI error path: null client must be a strict error. --------
    let null_rc = unsafe { nexus_members_json(ptr::null_mut(), GID.as_ptr(), GID.len(), &mut empty_buf()) };
    cases.insert(
        "null_client_error".into(),
        json!({"rc": null_rc, "error": last_error()}),
    );

    unsafe { nexus_client_free(a) };
    unsafe { nexus_client_free(b) };

    let report = json!({
        "probe": "stage13-ffi-roster",
        "generated_at_unix": std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0),
        "comment": "raw C ABI behaviour of nexus_members_json vs nexus_member_leaves_json",
        "cases": cases,
    });
    let out = serde_json::to_string_pretty(&report).expect("serialize report");
    println!("{out}");
    if let Ok(path) = std::env::var("STAGE13_PROBE_OUT") {
        if let Err(e) = std::fs::write(&path, &out) {
            eprintln!("cannot write STAGE13_PROBE_OUT={path}: {e}");
        }
    }
}
