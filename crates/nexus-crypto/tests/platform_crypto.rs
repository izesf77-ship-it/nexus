//! The platform-crypto C ABI: the five primitives Android needs because it has
//! no CryptoKit. Every case here is a published test vector or a property that
//! the two platforms must agree on, so a passing run means an Android device
//! derives exactly the same bytes as an iPhone from the same seed or key.

use nexus_crypto::ffi::{
    nexus_aes256gcm_open, nexus_aes256gcm_seal, nexus_buf_free, nexus_chacha20poly1305_open,
    nexus_chacha20poly1305_seal, nexus_ed25519_public, nexus_ed25519_sign, nexus_hkdf_sha256,
    nexus_last_error, nexus_sha256, NexusBuf,
};

fn buf_bytes(buf: NexusBuf) -> Vec<u8> {
    let out = unsafe { std::slice::from_raw_parts(buf.ptr, buf.len) }.to_vec();
    unsafe { nexus_buf_free(buf) };
    out
}

fn last_error() -> String {
    unsafe { std::ffi::CStr::from_ptr(nexus_last_error()) }
        .to_string_lossy()
        .into_owned()
}

fn hkdf(ikm: &[u8], salt: &[u8], info: &[u8], len: usize) -> Vec<u8> {
    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe {
        nexus_hkdf_sha256(
            ikm.as_ptr(),
            ikm.len(),
            salt.as_ptr(),
            salt.len(),
            info.as_ptr(),
            info.len(),
            len,
            &mut out,
        )
    };
    assert_eq!(rc, 0, "hkdf failed: {}", last_error());
    buf_bytes(out)
}

fn seal(key: &[u8], nonce: &[u8], aad: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe {
        nexus_chacha20poly1305_seal(
            key.as_ptr(),
            key.len(),
            nonce.as_ptr(),
            nonce.len(),
            aad.as_ptr(),
            aad.len(),
            plaintext.as_ptr(),
            plaintext.len(),
            &mut out,
        )
    };
    if rc != 0 {
        return Err(last_error());
    }
    Ok(buf_bytes(out))
}

fn open(key: &[u8], nonce: &[u8], aad: &[u8], sealed: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe {
        nexus_chacha20poly1305_open(
            key.as_ptr(),
            key.len(),
            nonce.as_ptr(),
            nonce.len(),
            aad.as_ptr(),
            aad.len(),
            sealed.as_ptr(),
            sealed.len(),
            &mut out,
        )
    };
    if rc != 0 {
        return Err(last_error());
    }
    Ok(buf_bytes(out))
}

fn unhex(s: &str) -> Vec<u8> {
    hex::decode(s.replace([' ', '\n'], "")).expect("test vector hex")
}

/// RFC 8032 §7.1, test 1. The seed below must produce this exact public key and
/// signature; anything else means Android devices would present certificates
/// the server cannot verify.
#[test]
fn ed25519_matches_rfc8032() {
    let seed = unhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60");
    let expected_public = unhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");

    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe { nexus_ed25519_public(seed.as_ptr(), seed.len(), &mut out) };
    assert_eq!(rc, 0, "public key failed: {}", last_error());
    assert_eq!(buf_bytes(out), expected_public);

    let mut sig = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc =
        unsafe { nexus_ed25519_sign(seed.as_ptr(), seed.len(), std::ptr::null(), 0, &mut sig) };
    assert_eq!(rc, 0, "sign failed: {}", last_error());
    assert_eq!(
        buf_bytes(sig),
        unhex(
            "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155\
             5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
        )
    );
}

#[test]
fn ed25519_rejects_wrong_seed_length() {
    let seed = [0u8; 31];
    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe { nexus_ed25519_public(seed.as_ptr(), seed.len(), &mut out) };
    assert_ne!(rc, 0);
    assert!(last_error().contains("32 bytes"), "{}", last_error());
}

#[test]
fn diagnostic_belongs_to_the_calling_thread() {
    // No other test can influence either thread's initial state.
    std::thread::spawn(|| {
        assert_eq!(last_error(), "");
        ed25519_rejects_wrong_seed_length();
        let original = last_error();
        let other = std::thread::spawn(last_error).join().unwrap();
        assert_eq!(other, "");
        assert_eq!(last_error(), original);
    })
    .join()
    .unwrap();
}

/// RFC 5869 test case 1: the derivation both platforms use for `auth_secret`.
#[test]
fn hkdf_matches_rfc5869() {
    let ikm = unhex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b");
    let salt = unhex("000102030405060708090a0b0c");
    let info = unhex("f0f1f2f3f4f5f6f7f8f9");
    assert_eq!(
        hkdf(&ikm, &salt, &info, 42),
        unhex(
            "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf\
             34007208d5b887185865"
        )
    );
}

/// The exact `auth_secret` derivation from `RecoveryCrypto.swift`, so a key
/// typed on Android proves the same identity as on iOS.
#[test]
fn auth_secret_is_stable() {
    let key = [7u8; 20];
    let first = hkdf(&key, b"nexus-recovery-auth-v1|alice", b"nexus.auth.v1", 32);
    assert_eq!(first.len(), 32);

    // HKDF itself is case-sensitive. The client lowercases the username before
    // building the salt, so "ALICE" reaches this function as "alice" — the
    // equivalence belongs to the caller, and this test pins the primitive.
    let upper = hkdf(&key, b"nexus-recovery-auth-v1|ALICE", b"nexus.auth.v1", 32);
    assert_ne!(first, upper);

    let other = hkdf(&key, b"nexus-recovery-auth-v1|bob", b"nexus.auth.v1", 32);
    assert_ne!(first, other);
}

#[test]
fn sha256_matches_fips_vector() {
    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe { nexus_sha256(b"abc".as_ptr(), 3, &mut out) };
    assert_eq!(rc, 0);
    assert_eq!(
        buf_bytes(out),
        unhex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    );
}

/// RFC 8439 §2.8.2. The escrow blob is `ciphertext ‖ tag` with a 16-byte tag at
/// the end — the layout CryptoKit's `ChaChaPoly.SealedBox` is serialised into.
#[test]
fn chacha20poly1305_matches_rfc8439() {
    let key = unhex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f");
    let nonce = unhex("070000004041424344454647");
    let aad = unhex("50515253c0c1c2c3c4c5c6c7");
    let plaintext = b"Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";

    let sealed = seal(&key, &nonce, &aad, plaintext).expect("seal");
    assert_eq!(
        sealed,
        unhex(
            "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6\
             3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36\
             92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc\
             3ff4def08e4b7a9de576d26586cec64b6116\
             1ae10b594f09e26a7e902ecbd0600691"
        )
    );
    assert_eq!(open(&key, &nonce, &aad, &sealed).expect("open"), plaintext);
}

/// A single flipped bit anywhere in the box, or a different AAD, must fail
/// loudly instead of returning garbage that the caller might install as an
/// account key.
#[test]
fn chacha20poly1305_rejects_tampering() {
    let key = [3u8; 32];
    let nonce = [4u8; 12];
    let sealed = seal(&key, &nonce, b"nexus-escrow-v1|alice", b"payload").expect("seal");

    for index in 0..sealed.len() {
        let mut broken = sealed.clone();
        broken[index] ^= 0x01;
        assert!(
            open(&key, &nonce, b"nexus-escrow-v1|alice", &broken).is_err(),
            "byte {index} was accepted after tampering"
        );
    }

    assert!(open(&key, &nonce, b"nexus-escrow-v1|bob", &sealed).is_err());
    assert!(open(&[5u8; 32], &nonce, b"nexus-escrow-v1|alice", &sealed).is_err());
    assert!(open(&key, &nonce, b"nexus-escrow-v1|alice", &sealed[..15]).is_err());
}

/// Round-trip of the exact escrow plaintext: version, algorithm byte, seed and
/// SHA-256 fingerprint of the account public key.
#[test]
fn escrow_plaintext_round_trips() {
    let key = hkdf(
        &[9u8; 20],
        b"escrow-salt-of-32-bytes-long-abcdef",
        b"nexus.escrow.v1",
        32,
    );
    let nonce = [1u8; 12];
    let seed = [0x42u8; 32];
    let public = {
        let mut out = NexusBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
        };
        let rc = unsafe { nexus_ed25519_public(seed.as_ptr(), seed.len(), &mut out) };
        assert_eq!(rc, 0);
        buf_bytes(out)
    };
    let mut digest = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe { nexus_sha256(public.as_ptr(), public.len(), &mut digest) };
    assert_eq!(rc, 0);
    let fingerprint = buf_bytes(digest);

    let mut plaintext = vec![1u8, 1u8];
    plaintext.extend_from_slice(&seed);
    plaintext.extend_from_slice(&fingerprint);
    assert_eq!(plaintext.len(), 66);

    let aad = b"nexus-escrow-v1|alice";
    let sealed = seal(&key, &nonce, aad, &plaintext).expect("seal");
    let opened = open(&key, &nonce, aad, &sealed).expect("open");
    assert_eq!(opened, plaintext);
    assert_eq!(&opened[2..34], &seed);
}

// ---------------------------------------------------------------------------
// AES-256-GCM (NXMF media blocks)
// ---------------------------------------------------------------------------

fn aes_seal(key: &[u8], nonce: &[u8], aad: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe {
        nexus_aes256gcm_seal(
            key.as_ptr(),
            key.len(),
            nonce.as_ptr(),
            nonce.len(),
            aad.as_ptr(),
            aad.len(),
            plaintext.as_ptr(),
            plaintext.len(),
            &mut out,
        )
    };
    if rc != 0 {
        return Err(last_error());
    }
    Ok(buf_bytes(out))
}

fn aes_open(key: &[u8], aad: &[u8], sealed: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = NexusBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
    };
    let rc = unsafe {
        nexus_aes256gcm_open(
            key.as_ptr(),
            key.len(),
            aad.as_ptr(),
            aad.len(),
            sealed.as_ptr(),
            sealed.len(),
            &mut out,
        )
    };
    if rc != 0 {
        return Err(last_error());
    }
    Ok(buf_bytes(out))
}

#[test]
fn aes256gcm_matches_nist_vector() {
    // NIST GCM test case 13 (AES-256, all-zero key and IV).
    let key = [0u8; 32];
    let nonce = [0u8; 12];
    let plaintext = [0u8; 16];
    let sealed = aes_seal(&key, &nonce, &[], &plaintext).expect("seal");
    let hex: String = sealed.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(
        hex,
        "000000000000000000000000cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919",
        "NXMF blocks must match CryptoKit's AES.GCM combined layout"
    );
    assert_eq!(aes_open(&key, &[], &sealed).expect("open"), plaintext);
}

#[test]
fn aes256gcm_rejects_wrong_aad_and_tampering() {
    let key = [7u8; 32];
    let nonce = [9u8; 12];
    let sealed = aes_seal(&key, &nonce, b"nexus-media-v1|abc", b"payload").expect("seal");
    assert!(aes_open(&key, b"nexus-media-v1|xyz", &sealed).is_err());

    let mut broken = sealed.clone();
    let last = broken.len() - 1;
    broken[last] ^= 0x01;
    assert!(aes_open(&key, b"nexus-media-v1|abc", &broken).is_err());

    let mut moved = sealed.clone();
    moved[0] ^= 0x01; // nonce is part of the box and must be authenticated
    assert!(aes_open(&key, b"nexus-media-v1|abc", &moved).is_err());
}
