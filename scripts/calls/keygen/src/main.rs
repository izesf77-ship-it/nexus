//! Test-only helper for the two-client call harness.
//!
//! Derives the real per-call E2EE media key with `nexus-crypto` (the same MLS
//! exporter path the product uses, see `docs/calls/E2EE.md`) for two
//! independent in-memory MLS clients that form a direct-chat group, and prints
//! the result as one JSON line on stdout.
//!
//! The harness feeds each participant the key its own client derived. If the
//! two derivations disagreed, LiveKit's frame cryptor would fail to decrypt the
//! peer's media and the media assertions would fail -- so the harness proves
//! "same MLS state => same key" on the media plane, not only in a unit test.
//!
//! Usage:
//!   nexus-call-keygen <group_id> <call_id> <wrong_call_id>
//!
//! Output (single JSON line):
//!   {"ok":true,"epoch":N,"roster_digest":"<hex>","keys_equal":true,
//!    "key_a":"<hex>","key_b":"<hex>","wrong_key":"<hex>",
//!    "envelope_bytes":N,"envelope_accepted":true,
//!    "keys_distinct":true}
//!
//! This binary is never shipped to devices and never writes key material to
//! disk. It is a test fixture for the harness only.

use std::process::ExitCode;

use nexus_crypto::Client;

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn fail(msg: impl std::fmt::Display) -> ExitCode {
    eprintln!("nexus-call-keygen: {msg}");
    ExitCode::from(2)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() != 3 {
        eprintln!("usage: nexus-call-keygen <group_id> <call_id> <wrong_call_id>");
        return ExitCode::from(64);
    }
    let group_id = args[0].as_bytes();
    let call_id = args[1].as_bytes();
    let wrong_call_id = args[2].as_bytes();

    match run(group_id, call_id, wrong_call_id) {
        Ok(line) => {
            println!("{line}");
            ExitCode::SUCCESS
        }
        Err(e) => fail(e),
    }
}

fn run(group_id: &[u8], call_id: &[u8], wrong_call_id: &[u8]) -> Result<String, Box<dyn std::error::Error>> {
    // Two independent clients, each with its own identity/state: the same shape
    // as two devices of the two accounts in a direct-chat MLS group.
    let mut a = Client::new(b"harness-device-a")?;
    let mut b = Client::new(b"harness-device-b")?;
    a.create_group(group_id)?;
    let add = a.add_member(group_id, &b.key_package()?)?;
    b.join_group(group_id, &add.welcome)?;

    // Each side derives the key locally from its own MLS state.
    let key_a = a.export_call_key(group_id, call_id, None)?;
    let key_b = b.export_call_key(group_id, call_id, None)?;
    let keys_equal = key_a.key_bytes() == key_b.key_bytes()
        && key_a.epoch() == key_b.epoch()
        && key_a.roster_digest() == key_b.roster_digest();
    if !keys_equal {
        return Err("the two clients derived different keys".into());
    }

    // The confirmation envelope (docs/calls/E2EE.md §4) must verify on the peer.
    let envelope = a.call_key_envelope(group_id, call_id, Some(key_a.epoch()))?;
    let accepted = b.accept_call_key_envelope(group_id, call_id, &envelope)?;
    let envelope_accepted = accepted.key_bytes() == key_a.key_bytes() && accepted.epoch() == key_a.epoch();
    if !envelope_accepted {
        return Err("peer did not accept the call-key envelope".into());
    }

    // A key derived for a *different* call id is a legitimate but wrong key for
    // this call: the harness feeds it to one participant to prove the media
    // plane fails closed instead of decrypting with the wrong key.
    let wrong_key = a.export_call_key(group_id, wrong_call_id, None)?;
    let keys_distinct = wrong_key.key_bytes() != key_a.key_bytes();
    if !keys_distinct {
        return Err("call id is not bound into the key".into());
    }

    Ok(format!(
        concat!(
            "{{\"ok\":true,\"epoch\":{},\"roster_digest\":\"{}\",\"keys_equal\":{},",
            "\"key_a\":\"{}\",\"key_b\":\"{}\",\"wrong_key\":\"{}\",",
            "\"envelope_bytes\":{},\"envelope_accepted\":{},\"keys_distinct\":{}}}"
        ),
        key_a.epoch(),
        hex(&key_a.roster_digest()),
        keys_equal,
        hex(key_a.key_bytes()),
        hex(key_b.key_bytes()),
        hex(wrong_key.key_bytes()),
        envelope.len(),
        envelope_accepted,
        keys_distinct,
    ))
}
