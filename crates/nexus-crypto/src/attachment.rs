//! Attachment encryption for E2EE chats.
//!
//! The server only ever sees `ciphertext`. The file key and nonce travel inside
//! an MLS application message; SHA-256 over the ciphertext detects corruption.

use aes_gcm::aead::{Aead, OsRng};
use aes_gcm::{Aes256Gcm, KeyInit, Nonce};
use rand_core::RngCore;
use sha2::{Digest, Sha256};

use crate::Error;

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct FileManifest {
    pub key_b64: String,
    pub nonce_b64: String,
    pub sha256_hex: String,
    pub size: u64,
}

#[derive(Debug, Clone)]
pub struct EncryptedFile {
    pub ciphertext: Vec<u8>,
    pub key: [u8; 32],
    pub nonce: [u8; 12],
    pub sha256: [u8; 32],
}

impl EncryptedFile {
    /// JSON that is placed inside the MLS application message (never sent to
    /// the server as plaintext metadata).
    pub fn manifest(&self) -> FileManifest {
        FileManifest {
            key_b64: b64(&self.key),
            nonce_b64: b64(&self.nonce),
            sha256_hex: hex(&self.sha256),
            size: self.ciphertext.len() as u64,
        }
    }
}

/// Encrypts a file with a fresh random 256-bit key and 96-bit nonce.
pub fn encrypt_file(plaintext: &[u8]) -> Result<EncryptedFile, Error> {
    let mut key = [0u8; 32];
    let mut nonce = [0u8; 12];
    let mut rng = OsRng;
    rng.fill_bytes(&mut key);
    rng.fill_bytes(&mut nonce);

    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|e| Error::Attachment(e.to_string()))?;
    let ciphertext = cipher
        .encrypt(Nonce::from_slice(&nonce), plaintext)
        .map_err(|e| Error::Attachment(format!("aes-gcm: {e}")))?;
    let sha256: [u8; 32] = Sha256::digest(&ciphertext).into();

    Ok(EncryptedFile {
        ciphertext,
        key,
        nonce,
        sha256,
    })
}

/// Decrypts and verifies integrity before returning plaintext.
pub fn decrypt_file(
    ciphertext: &[u8],
    key: &[u8; 32],
    nonce: &[u8; 12],
    expected_sha256: &[u8; 32],
) -> Result<Vec<u8>, Error> {
    let actual: [u8; 32] = Sha256::digest(ciphertext).into();
    if &actual != expected_sha256 {
        return Err(Error::Attachment("sha256 mismatch".into()));
    }
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|e| Error::Attachment(e.to_string()))?;
    cipher
        .decrypt(Nonce::from_slice(nonce), ciphertext)
        .map_err(|_| Error::Attachment("decryption failed".into()))
}

fn b64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
        out.push(ALPHABET[(n >> 18) as usize & 63] as char);
        out.push(ALPHABET[(n >> 12) as usize & 63] as char);
        if chunk.len() > 1 {
            out.push(ALPHABET[(n >> 6) as usize & 63] as char);
        }
        if chunk.len() > 2 {
            out.push(ALPHABET[n as usize & 63] as char);
        }
    }
    out
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
