//! One-request stdin/stdout adapter; no secret argv or plaintext temporary files.
//! All MLS operations use the existing persistent mobile crypto library.
use std::{io::{self, Read, Write}, path::Path};
use nexus_crypto::{Client, Error, Processed};
use serde_json::{json, Value};
use zeroize::Zeroizing;

fn string<'a>(v: &'a Value, field: &str) -> Result<&'a str, &'static str> {
    v[field].as_str().ok_or("invalid_request")
}
fn bytes(v: &Value, field: &str) -> Result<Vec<u8>, &'static str> {
    hex::decode(string(v, field)?).map_err(|_| "invalid_request")
}
fn operation(v: &Value) -> Result<Value, &'static str> {
    let op = string(v, "op")?;
    let id = string(v, "identity")?;
    let state = Path::new(string(v, "state")?);
    let key = Zeroizing::new(bytes(v, "key")?);
    if key.len() != 32 || id.len() != 26 || !id.bytes().all(|c| c.is_ascii_alphanumeric()) {
        return Err("invalid_request");
    }
    let mut c = if op == "initialize" && !state.exists() {
        Client::create(id.as_bytes(), state, &key).map_err(|_| "state_create_failed")?
    } else {
        Client::open(id.as_bytes(), state, &key).map_err(|_| "state_open_failed")?
    };
    if op == "initialize" { return Ok(json!({"ready":true})); }
    if op == "keyPackage" {
        return c.key_package().map(|b| json!({"data":hex::encode(b)})).map_err(|_| "keypackage_failed");
    }
    let gid = string(v,"group")?.as_bytes();
    if gid.is_empty() || gid.len()>128 { return Err("invalid_request"); }
    let result = match op {
        "groupInfo" => match c.epoch(gid) {
            Ok(epoch) => {
                let m = c.members(gid).map_err(|_| "group_info_failed")?;
                let identities: Vec<String> = m.into_iter().map(|m| String::from_utf8_lossy(&m.identity).into_owned()).collect();
                json!({"exists":true,"epoch":epoch,"members":identities})
            },
            Err(Error::UnknownGroup) => json!({"exists":false,"members":[]}),
            Err(_) => return Err("group_info_failed"),
        },
        "createGroup" => json!({"epoch":c.create_group(gid).map_err(|_| "create_group_failed")?}),
        "addMember" => {
            let add = c.add_member(gid, &bytes(v,"data")?).map_err(|_| "add_member_failed")?;
            json!({"commit":hex::encode(add.commit),"welcome":hex::encode(add.welcome),"epoch":add.epoch})
        },
        "joinGroup" => {
            let list = v["roster"].as_array().ok_or("invalid_request")?;
            if list.len() > 1024 { return Err("invalid_request"); }
            let allowed = list.iter().map(|d| d.as_str().map(|s| s.as_bytes().to_vec()).ok_or("invalid_request")).collect::<Result<Vec<_>,_>>()?;
            let epoch = c.join_group_checked(gid,&bytes(v,"data")?,string(v,"sender")?.as_bytes(),&allowed)
                .map_err(|e| match e { Error::GroupMismatch=>"group_mismatch", Error::SenderMismatch=>"sender_mismatch", Error::WelcomeRosterMismatch=>"roster_mismatch", _=>"join_failed" })?;
            json!({"epoch":epoch})
        },
        "callKeyExport" | "callKeyEnvelope" | "callKeyAccept" => {
            let call_id = string(v, "call")?.as_bytes();
            if call_id.len() != 26 || !call_id.iter().all(|c| c.is_ascii_alphanumeric()) { return Err("invalid_request"); }
            let expected = match v.get("epoch") { Some(x) => Some(x.as_u64().ok_or("invalid_request")?), None => None };
            if op == "callKeyEnvelope" {
                let b = Zeroizing::new(c.call_key_envelope(gid, call_id, expected).map_err(|_| "call_key_failed")?);
                json!({"envelope":hex::encode(&*b)})
            } else {
                let k = if op == "callKeyExport" {
                    c.export_call_key(gid, call_id, expected)
                } else {
                    let envelope = Zeroizing::new(bytes(v, "data")?);
                    c.accept_call_key_envelope(gid, call_id, &envelope)
                }.map_err(|_| "call_key_failed")?;
                json!({"key":hex::encode(k.key_bytes()),"epoch":k.epoch()})
            }
        },
        "encrypt" => {
            let pt = Zeroizing::new(bytes(v,"data")?);
            let ct = c.encrypt(gid,&pt).map_err(|_| "encrypt_failed")?;
            json!({"data":hex::encode(ct)})
        },
        "process" => match c.process_from(gid,&bytes(v,"data")?,string(v,"sender")?.as_bytes()).map_err(|e| match e { Error::SenderMismatch => "sender_mismatch", _ => "process_failed" })? {
            Processed::Application(pt) => { let pt=Zeroizing::new(pt); json!({"kind":"application","data":hex::encode(&*pt)}) },
            Processed::Proposal => json!({"kind":"proposal"}),
            Processed::Commit {epoch} => json!({"kind":"commit","epoch":epoch}),
        },
        _ => return Err("invalid_request"),
    };
    Ok(result)
}
fn main() {
    let mut input = Zeroizing::new(String::new());
    let response = match io::stdin().take(4*1024*1024+1).read_to_string(&mut input) {
        Ok(size) if size <= 4*1024*1024 => match serde_json::from_str::<Value>(&input) {
            Ok(v) => match operation(&v) {
                Ok(data) => json!({"ok":true,"data":data}),
                Err(code) => json!({"ok":false,"error":code}),
            },
            Err(_) => json!({"ok":false,"error":"invalid_request"}),
        },
        _ => json!({"ok":false,"error":"invalid_request"}),
    };
    let _ = io::stdout().write_all(response.to_string().as_bytes());
}
