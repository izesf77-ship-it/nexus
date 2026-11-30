// Generates a static MLS fixture used by the Go integration test.
// Run with: cargo run -p nexus-crypto --example mls_fixture > testdata/mls_fixture.json
use nexus_crypto::Client;

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn main() {
    let mut a = Client::new(b"fixture-a").unwrap();
    let mut b = Client::new(b"fixture-b").unwrap();
    let gid = b"fixture-chat-01J8Z9K3M4N5P6Q7R8S9T0V1W2";

    a.create_group(gid).unwrap();
    let kp = b.key_package().unwrap();
    let add = a.add_member(gid, &kp).unwrap();
    b.join_group(gid, &add.welcome).unwrap();

    let plaintext = b"nexus-integration-fixture";
    let ciphertext = a.encrypt(gid, plaintext).unwrap();

    let out = serde_json::json!({
        "group_id_hex": hex(gid),
        "plaintext_hex": hex(plaintext),
        "welcome_hex": hex(&add.welcome),
        "commit_hex": hex(&add.commit),
        "ciphertext_hex": hex(&ciphertext),
        "ciphertext_len": ciphertext.len(),
    });
    println!("{}", serde_json::to_string_pretty(&out).unwrap());
}
