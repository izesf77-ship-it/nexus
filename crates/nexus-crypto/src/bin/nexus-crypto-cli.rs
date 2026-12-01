//! `nexus-crypto-cli` — a process-per-operation driver for the MLS core.
//!
//! The Go end-to-end test (`internal/poc/delivery/e2e_test.go`) runs the real
//! server, the real database and this binary as three separate processes. Each
//! invocation opens the encrypted state file, performs exactly one MLS
//! operation, persists the result and exits — the same lifecycle as a mobile
//! app that can be killed between any two operations.
//!
//! Nothing here is a test-only shortcut: the CLI goes through the same
//! `Client` API the iOS FFI uses, including the transactional state handling.

use std::env;
use std::fs;
use std::process::ExitCode;

use nexus_crypto::{Client, Processed};

const USAGE: &str = "\
usage:
  nexus-crypto-cli create        <identity> <state> <key-hex>
  nexus-crypto-cli keypackage    <identity> <state> <key-hex> <out>
  nexus-crypto-cli create-group  <identity> <state> <key-hex> <group-id-hex>
  nexus-crypto-cli add-member    <identity> <state> <key-hex> <group-id-hex> <keypackage-file>
  nexus-crypto-cli join          <identity> <state> <key-hex> <group-id-hex> <welcome-file>
  nexus-crypto-cli encrypt       <identity> <state> <key-hex> <group-id-hex> <plaintext-file> <ciphertext-out>
  nexus-crypto-cli process       <identity> <state> <key-hex> <group-id-hex> <message-file>
  nexus-crypto-cli members       <identity> <state> <key-hex> <group-id-hex>
  nexus-crypto-cli remove-member <identity> <state> <key-hex> <group-id-hex> <leaf-index>";

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("nexus-crypto-cli: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run(args: &[String]) -> Result<(), String> {
    let (cmd, rest) = args
        .split_first()
        .ok_or_else(|| format!("missing command\n{USAGE}"))?;

    match cmd.as_str() {
        "create" => {
            let [identity, state, key] = expect(rest, "create")?;
            Client::create(identity.as_bytes(), state, &hex_decode(key)?)
                .map(|_| ())
                .map_err(|e| e.to_string())
        }
        "keypackage" => {
            let [identity, state, key, out] = expect(rest, "keypackage")?;
            let mut client = open(identity, state, key)?;
            let kp = client.key_package().map_err(|e| e.to_string())?;
            fs::write(out, kp).map_err(|e| format!("write {out}: {e}"))
        }
        "create-group" => {
            let [identity, state, key, group] = expect(rest, "create-group")?;
            let mut client = open(identity, state, key)?;
            let epoch = client
                .create_group(&hex_decode(group)?)
                .map_err(|e| e.to_string())?;
            println!("{epoch}");
            Ok(())
        }
        "add-member" => {
            let [identity, state, key, group, kp_path] = expect(rest, "add-member")?;
            let mut client = open(identity, state, key)?;
            let kp = fs::read(kp_path).map_err(|e| format!("read {kp_path}: {e}"))?;
            let out = client
                .add_member(&hex_decode(group)?, &kp)
                .map_err(|e| e.to_string())?;
            let json = serde_json::json!({
                "commit_hex": hex_encode(&out.commit),
                "welcome_hex": hex_encode(&out.welcome),
                "epoch": out.epoch,
            });
            println!("{json}");
            Ok(())
        }
        "join" => {
            let [identity, state, key, group, welcome_path] = expect(rest, "join")?;
            let mut client = open(identity, state, key)?;
            let welcome =
                fs::read(welcome_path).map_err(|e| format!("read {welcome_path}: {e}"))?;
            let epoch = client
                .join_group(&hex_decode(group)?, &welcome)
                .map_err(|e| e.to_string())?;
            println!("{epoch}");
            Ok(())
        }
        "encrypt" => {
            let [identity, state, key, group, pt_path, ct_path] = expect(rest, "encrypt")?;
            let mut client = open(identity, state, key)?;
            let pt = fs::read(pt_path).map_err(|e| format!("read {pt_path}: {e}"))?;
            let ct = client
                .encrypt(&hex_decode(group)?, &pt)
                .map_err(|e| e.to_string())?;
            fs::write(ct_path, ct).map_err(|e| format!("write {ct_path}: {e}"))
        }
        "process" => {
            let [identity, state, key, group, msg_path] = expect(rest, "process")?;
            let mut client = open(identity, state, key)?;
            let msg = fs::read(msg_path).map_err(|e| format!("read {msg_path}: {e}"))?;
            let processed = client
                .process(&hex_decode(group)?, &msg)
                .map_err(|e| e.to_string())?;
            let json = match processed {
                Processed::Application(pt) => serde_json::json!({
                    "kind": "application",
                    "plaintext_hex": hex_encode(&pt),
                }),
                Processed::Proposal => serde_json::json!({ "kind": "proposal" }),
                Processed::Commit { epoch } => {
                    serde_json::json!({ "kind": "commit", "epoch": epoch })
                }
            };
            println!("{json}");
            Ok(())
        }
        "members" => {
            let [identity, state, key, group] = expect(rest, "members")?;
            let mut client = open(identity, state, key)?;
            let members = client
                .members(&hex_decode(group)?)
                .map_err(|e| e.to_string())?;
            let json = serde_json::to_string(&members).map_err(|e| e.to_string())?;
            println!("{json}");
            Ok(())
        }
        "remove-member" => {
            let [identity, state, key, group, leaf] = expect(rest, "remove-member")?;
            let mut client = open(identity, state, key)?;
            let leaf: u32 = leaf
                .parse()
                .map_err(|_| format!("leaf index is not a number: {leaf}"))?;
            let commit = client
                .remove_member(&hex_decode(group)?, leaf)
                .map_err(|e| e.to_string())?;
            println!("{}", hex_encode(&commit));
            Ok(())
        }
        "-h" | "--help" | "help" => {
            println!("{USAGE}");
            Ok(())
        }
        other => Err(format!("unknown command `{other}`\n{USAGE}")),
    }
}

/// Opens an existing device state. `create` is the only command that does not
/// go through here: every other operation must continue an existing identity.
fn open(identity: &str, state: &str, key_hex: &str) -> Result<Client, String> {
    let key = hex_decode(key_hex)?;
    Client::open(identity.as_bytes(), state, &key).map_err(|e| e.to_string())
}

fn expect<'a, const N: usize>(args: &'a [String], cmd: &str) -> Result<[&'a String; N], String> {
    if args.len() != N {
        return Err(format!(
            "{cmd} takes {N} arguments, got {}\n{USAGE}",
            args.len()
        ));
    }
    let mut out = [&args[0]; N];
    for (slot, value) in out.iter_mut().zip(args) {
        *slot = value;
    }
    Ok(out)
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
