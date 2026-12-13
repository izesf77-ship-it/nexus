//! Stage-15 QA probe: the real `nexus-crypto` MLS core, driven one operation at
//! a time (the same lifecycle as an app that may be killed between operations).
//!
//! This is a *test fixture*, never shipped. It exposes only the operations the
//! stage-15 QA harness cannot do with `nexus-crypto-cli` alone:
//!
//!   state     <identity> <state> <key-hex> <group-hex>
//!       -> {"epoch":N,"members":[...]}
//!   callkey   <identity> <state> <key-hex> <group-hex> <call-id-hex>
//!       -> {"epoch":N,"key_hex":"...","roster_digest_hex":"..."}
//!   envelope  <identity> <state> <key-hex> <group-hex> <call-id-hex> <out-file>
//!       -> {"epoch":N,"key_hex":"...","roster_digest_hex":"...",
//!           "envelope_hex":"...","envelope_bytes":N}
//!   accept    <identity> <state> <key-hex> <group-hex> <call-id-hex> <envelope-file>
//!       -> {"accepted":true,"epoch":N,"key_hex":"...","roster_digest_hex":"..."}
//!
//! Identities, state files and keys are exactly the ones `nexus-crypto-cli`
//! uses, so the harness can interleave CLI operations (create-group, add-member,
//! join, encrypt, process) with probe operations (epoch/roster check, call-key
//! export, NXEK envelope build/accept) on the same device state.

use std::fs;
use std::process::ExitCode;

use nexus_crypto::Client;

const USAGE: &str = "\
usage:
  stage15-probe state    <identity> <state> <key-hex> <group-id-hex>
  stage15-probe callkey  <identity> <state> <key-hex> <group-id-hex> <call-id-hex>
  stage15-probe envelope <identity> <state> <key-hex> <group-id-hex> <call-id-hex> <envelope-out>
  stage15-probe accept   <identity> <state> <key-hex> <group-id-hex> <call-id-hex> <envelope-in>";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(line) => {
            println!("{line}");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("stage15-probe: {e}\n{USAGE}");
            ExitCode::FAILURE
        }
    }
}

fn run(args: &[String]) -> Result<String, Box<dyn std::error::Error>> {
    let (cmd, rest) = args.split_first().ok_or("missing command")?;
    match cmd.as_str() {
        "state" => {
            let [identity, state, key, group] = expect::<4>(rest, "state")?;
            let mut client = open(identity, state, key)?;
            let group = hex_decode(group)?;
            let epoch = client.epoch(&group).map_err(fmt_err)?;
            let members = client.members(&group).map_err(fmt_err)?;
            Ok(serde_json::json!({
                "epoch": epoch,
                "members": serde_json::to_value(&members)?,
            })
            .to_string())
        }
        "callkey" => {
            let [identity, state, key, group, call] = expect::<5>(rest, "callkey")?;
            let mut client = open(identity, state, key)?;
            let group = hex_decode(group)?;
            let call = hex_decode(call)?;
            let key = client
                .export_call_key(&group, &call, None)
                .map_err(fmt_err)?;
            Ok(serde_json::json!({
                "epoch": key.epoch(),
                "key_hex": hex_encode(key.key_bytes()),
                "roster_digest_hex": hex_encode(&key.roster_digest()),
            })
            .to_string())
        }
        "envelope" => {
            let [identity, state, key, group, call, out] = expect::<6>(rest, "envelope")?;
            let mut client = open(identity, state, key)?;
            let group = hex_decode(group)?;
            let call = hex_decode(call)?;
            // export first so the probe can report the exact key the envelope
            // confirms; both calls record the same derivation (idempotent).
            let derived = client
                .export_call_key(&group, &call, None)
                .map_err(fmt_err)?;
            let envelope = client
                .call_key_envelope(&group, &call, Some(derived.epoch()))
                .map_err(fmt_err)?;
            fs::write(out, &envelope)?;
            Ok(serde_json::json!({
                "epoch": derived.epoch(),
                "key_hex": hex_encode(derived.key_bytes()),
                "roster_digest_hex": hex_encode(&derived.roster_digest()),
                "envelope_hex": hex_encode(&envelope),
                "envelope_bytes": envelope.len(),
            })
            .to_string())
        }
        "accept" => {
            let [identity, state, key, group, call, envelope] = expect::<6>(rest, "accept")?;
            let mut client = open(identity, state, key)?;
            let group = hex_decode(group)?;
            let call = hex_decode(call)?;
            let envelope = fs::read(envelope)?;
            let accepted = client
                .accept_call_key_envelope(&group, &call, &envelope)
                .map_err(fmt_err)?;
            Ok(serde_json::json!({
                "accepted": true,
                "epoch": accepted.epoch(),
                "key_hex": hex_encode(accepted.key_bytes()),
                "roster_digest_hex": hex_encode(&accepted.roster_digest()),
            })
            .to_string())
        }
        "-h" | "--help" | "help" => Ok(USAGE.to_string()),
        other => Err(format!("unknown command `{other}`").into()),
    }
}

fn open(identity: &str, state: &str, key_hex: &str) -> Result<Client, Box<dyn std::error::Error>> {
    let key = hex_decode(key_hex)?;
    Client::open(identity.as_bytes(), state, &key).map_err(|e| e.into())
}

fn expect<'a, const N: usize>(
    args: &'a [String],
    cmd: &str,
) -> Result<[&'a String; N], Box<dyn std::error::Error>> {
    if args.len() != N {
        return Err(format!("{cmd} takes {N} arguments, got {}", args.len()).into());
    }
    let mut out = [&args[0]; N];
    for (slot, value) in out.iter_mut().zip(args) {
        *slot = value;
    }
    Ok(out)
}

fn fmt_err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn hex_encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(DIGITS[(b >> 4) as usize] as char);
        out.push(DIGITS[(b & 0x0f) as usize] as char);
    }
    out
}

fn hex_decode(s: &str) -> Result<Vec<u8>, String> {
    let s = s.trim();
    if s.len() % 2 != 0 {
        return Err(format!("hex string has odd length: {}", s.len()));
    }
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(s.len() / 2);
    for pair in bytes.chunks(2) {
        let hi = hex_val(pair[0])?;
        let lo = hex_val(pair[1])?;
        out.push(hi << 4 | lo);
    }
    Ok(out)
}

fn hex_val(c: u8) -> Result<u8, String> {
    match c {
        b'0'..=b'9' => Ok(c - b'0'),
        b'a'..=b'f' => Ok(c - b'a' + 10),
        b'A'..=b'F' => Ok(c - b'A' + 10),
        _ => Err(format!("invalid hex character: {}", c as char)),
    }
}
