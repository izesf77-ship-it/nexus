//! Exercise the actual CLI entry point in a new subprocess for every operation.
//! Only isolated local MLS state, no production account, network or media.
use serde_json::{json, Value};
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{SystemTime,UNIX_EPOCH};

const ALICE: &str = "01J8Z9K3M4N5P6Q7R8S9T0V1W1";
const BOB: &str = "01J8Z9K3M4N5P6Q7R8S9T0V1W2";
const GROUP: &str = "01J8Z9K3M4N5P6Q7R8S9T0V1W3";
const ALEASE: &str = "0123456789abcdef0123456789abcdef";
const BLEASE: &str = "abcdef0123456789abcdef0123456789";
const NEW_LEASE: &str = "fedcba9876543210fedcba9876543210";
const ALPHABET: &[u8] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

fn call_id(ms:u64, tail:u8)->String {
    let mut bytes=[b'0';26];let mut value=ms;
    for i in (0..10).rev(){bytes[i]=ALPHABET[(value&31)as usize];value>>=5;}
    bytes[25]=tail;String::from_utf8(bytes.to_vec()).unwrap()
}
fn millis()->u64 { SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as u64 }

struct Temp(PathBuf);
impl Temp {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("nexus-cli-calls-{}-{}",std::process::id(),millis()));
        std::fs::create_dir(&dir).unwrap();
        Self(dir)
    }
}
impl Drop for Temp { fn drop(&mut self){let _=std::fs::remove_dir_all(&self.0);} }
struct Device { id: &'static str, path:PathBuf }
impl Device {
    fn invoke(&self,op:&str,fields:Value)->Value {
        let mut v=json!({"op":op,"identity":self.id,"state":self.path,"key":"11".repeat(32)});
        for (k,x) in fields.as_object().unwrap(){v[k]=x.clone();}
        let mut child=Command::new(env!("CARGO_BIN_EXE_nexus-desktop-crypto"))
            .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().unwrap();
        child.stdin.take().unwrap().write_all(v.to_string().as_bytes()).unwrap();
        let out=child.wait_with_output().unwrap();
        assert!(out.status.success());
        serde_json::from_slice(&out.stdout).unwrap()
    }
    fn ok(&self,op:&str,fields:Value)->Value {
        let r=self.invoke(op,fields);
        assert_eq!(r["ok"], true, "operation {op} failed with {:?}",r["error"]);
        r["data"].clone()
    }
    fn deny(&self,op:&str,fields:Value){
        let r=self.invoke(op,fields);
        assert_eq!(r["ok"],false,"operation {op} must fail closed");
        assert!(r.get("data").is_none(),"no call material may escape on denied op");
    }
}
#[test]
fn cli_call_registry_survives_every_subprocess_and_retirement_blocks_all_operations() {
    let tmp=Temp::new();
    let a=Device{id:ALICE,path:tmp.0.join("alice.nxms")};
    let b=Device{id:BOB,path:tmp.0.join("bob.nxms")};
    a.ok("initialize",json!({}));b.ok("initialize",json!({}));
    let kp=b.ok("keyPackage",json!({}));
    a.ok("createGroup",json!({"group":GROUP}));
    let add=a.ok("addMember",json!({"group":GROUP,"data":kp["data"]}));
    b.ok("joinGroup",json!({"group":GROUP,"data":add["welcome"],"sender":ALICE,"roster":[ALICE,BOB]}));
    let now=millis();let call=call_id(now,b'1');
    let key=a.ok("callKeyExport",json!({"group":GROUP,"call":call,"lease":ALEASE,"epoch":add["epoch"]}));
    let env=a.ok("callKeyEnvelope",json!({"group":GROUP,"call":call,"lease":ALEASE,"epoch":add["epoch"]}));
    let encrypted=a.ok("encrypt",json!({"group":GROUP,"data":env["envelope"]}));
    let processed=b.ok("process",json!({"group":GROUP,"data":encrypted["data"],"sender":ALICE}));
    assert_eq!(processed["kind"],"application");
    let other=b.ok("callKeyAccept",json!({"group":GROUP,"call":call,"lease":BLEASE,"data":processed["data"]}));
    assert_eq!(key["key"],other["key"]);assert_eq!(key["epoch"],other["epoch"]);
    assert_eq!(a.ok("callKeyCheck",json!({"group":GROUP,"call":call,"lease":ALEASE,"epoch":key["epoch"]}))["valid"],true);
    let same=a.ok("callKeyExport",json!({"group":GROUP,"call":call,"lease":ALEASE,"epoch":key["epoch"]}));
    assert_eq!(key["key"],same["key"]);
    a.deny("callKeyExport",json!({"group":GROUP,"call":call,"lease":NEW_LEASE}));
    a.deny("callKeyEnvelope",json!({"group":GROUP,"call":call})); // missing host lease
    a.deny("callKeyCheck",json!({"group":GROUP,"call":call,"lease":ALEASE,"epoch":999}));
    a.ok("callKeyRetire",json!({"call":call}));a.ok("callKeyRetire",json!({"call":call}));
    for op in ["callKeyExport","callKeyEnvelope","callKeyCheck","callKeyAccept"] {
        a.deny(op,json!({"group":GROUP,"call":call,"lease":ALEASE,"epoch":key["epoch"],"data":env["envelope"]}));
    }
    let before=call_id(now,b'2');
    b.ok("callKeyRetire",json!({"call":before}));
    b.deny("callKeyExport",json!({"group":GROUP,"call":before,"lease":BLEASE}));
    let expired=call_id(now-25*60*60*1000,b'3');
    b.deny("callKeyExport",json!({"group":GROUP,"call":expired,"lease":BLEASE}));
    let future=call_id(now+6*60*1000,b'4');
    b.deny("callKeyExport",json!({"group":GROUP,"call":future,"lease":BLEASE}));
    // Unrelated call metadata must not damage the normal MLS chat state.
    let ct=b.ok("encrypt",json!({"group":GROUP,"data":"68656c6c6f"}));
    assert_eq!(a.ok("process",json!({"group":GROUP,"data":ct["data"],"sender":BOB}))["data"],"68656c6c6f");
}
