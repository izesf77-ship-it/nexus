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

// ---------------------------------------------------------------------------
// Chunked attachment encryption (Stage 3 hardening)
// ---------------------------------------------------------------------------
//
// Design notes (docs/stage3/ATTACHMENT_SECURITY.md):
// - A fresh 256-bit key, 128-bit file id and 64-bit nonce prefix per file.
// - Nonce per chunk = prefix(8) || big-endian chunk index(4). With a per-file
//   random key this makes nonce reuse impossible unless the key repeats.
// - AAD binds: file id, schema version, total chunks, chunk index and a final
//   chunk flag. Reordering, dropping chunks or truncating the tail fails.
// - This is a chunked AEAD construction, not the full STREAM construction; the
//   differences and remaining limits are documented in ATTACHMENT_SECURITY.md.

pub const CHUNK_SIZE: usize = 1024 * 1024;
pub const MAX_FILE_BYTES: usize = 2 * 1024 * 1024 * 1024;
pub const MAX_CHUNKS: usize = (MAX_FILE_BYTES / CHUNK_SIZE) + 1;

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct ChunkedManifest {
    pub version: u8,
    pub file_id_hex: String,
    pub nonce_prefix_hex: String,
    pub key_b64: String,
    pub sha256_hex: String,
    pub size: u64,
    pub chunk_size: u64,
    pub chunk_count: u64,
}

#[derive(Debug, Clone)]
pub struct ChunkedFile {
    pub manifest: ChunkedManifest,
    pub chunks: Vec<Vec<u8>>,
    pub file_id: [u8; 16],
    pub nonce_prefix: [u8; 8],
    pub key: [u8; 32],
}

impl ChunkedFile {
    pub fn manifest_json(&self) -> Vec<u8> {
        serde_json::to_vec(&self.manifest).expect("manifest is serializable")
    }
}

fn chunk_nonce(prefix: &[u8; 8], index: u32) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[..8].copy_from_slice(prefix);
    nonce[8..].copy_from_slice(&index.to_be_bytes());
    nonce
}

fn chunk_aad(file_id: &[u8; 16], total: u32, index: u32, final_chunk: bool) -> [u8; 26] {
    let mut aad = [0u8; 26];
    aad[..16].copy_from_slice(file_id);
    aad[16] = 2; // manifest/schema version
    aad[17] = u8::from(final_chunk);
    aad[18..22].copy_from_slice(&total.to_be_bytes());
    aad[22..26].copy_from_slice(&index.to_be_bytes());
    aad
}

pub fn encrypt_file_chunked(plaintext: &[u8]) -> Result<ChunkedFile, Error> {
    if plaintext.len() > MAX_FILE_BYTES {
        return Err(Error::Attachment("file exceeds 2 GiB limit".into()));
    }
    let total = ((plaintext.len() + CHUNK_SIZE - 1) / CHUNK_SIZE).max(1) as u32;
    if total as usize > MAX_CHUNKS {
        return Err(Error::Attachment("too many chunks".into()));
    }

    let mut key = [0u8; 32];
    let mut file_id = [0u8; 16];
    let mut nonce_prefix = [0u8; 8];
    let mut rng = OsRng;
    rng.fill_bytes(&mut key);
    rng.fill_bytes(&mut file_id);
    rng.fill_bytes(&mut nonce_prefix);

    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|e| Error::Attachment(e.to_string()))?;
    let mut chunks = Vec::with_capacity(total as usize);
    for (index, data) in plaintext.chunks(CHUNK_SIZE).enumerate() {
        let index = index as u32;
        let final_chunk = index + 1 == total;
        let nonce = chunk_nonce(&nonce_prefix, index);
        let aad = chunk_aad(&file_id, total, index, final_chunk);
        let ct = cipher
            .encrypt(
                Nonce::from_slice(&nonce),
                aes_gcm::aead::Payload {
                    msg: data,
                    aad: &aad,
                },
            )
            .map_err(|e| Error::Attachment(format!("aes-gcm: {e}")))?;
        chunks.push(ct);
    }
    // Empty files still produce one authenticated (empty) chunk.
    if chunks.is_empty() {
        let nonce = chunk_nonce(&nonce_prefix, 0);
        let aad = chunk_aad(&file_id, 1, 0, true);
        let ct = cipher
            .encrypt(
                Nonce::from_slice(&nonce),
                aes_gcm::aead::Payload {
                    msg: &[],
                    aad: &aad,
                },
            )
            .map_err(|e| Error::Attachment(format!("aes-gcm: {e}")))?;
        chunks.push(ct);
    }

    let sha256: [u8; 32] = Sha256::digest(plaintext).into();
    let manifest = ChunkedManifest {
        version: 2,
        file_id_hex: hex(&file_id),
        nonce_prefix_hex: hex(&nonce_prefix),
        key_b64: b64(&key),
        sha256_hex: hex(&sha256),
        size: plaintext.len() as u64,
        chunk_size: CHUNK_SIZE as u64,
        chunk_count: total as u64,
    };
    Ok(ChunkedFile {
        manifest,
        chunks,
        file_id,
        nonce_prefix,
        key,
    })
}

/// Decrypts chunks after validating the chunk count, final-chunk flag and the
/// overall plaintext hash. A reordered, duplicated, dropped or truncated chunk
/// fails authentication.
pub fn decrypt_file_chunked(
    chunks: &[Vec<u8>],
    key: &[u8; 32],
    file_id: &[u8; 16],
    nonce_prefix: &[u8; 8],
    total_chunks: u32,
    expected_sha256: &[u8; 32],
    expected_size: u64,
) -> Result<Vec<u8>, Error> {
    if chunks.len() != total_chunks as usize {
        return Err(Error::Attachment("chunk count mismatch".into()));
    }
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|e| Error::Attachment(e.to_string()))?;
    let mut out = Vec::with_capacity(expected_size as usize);
    for (index, ct) in chunks.iter().enumerate() {
        let index = index as u32;
        let final_chunk = index + 1 == total_chunks;
        let nonce = chunk_nonce(nonce_prefix, index);
        let aad = chunk_aad(file_id, total_chunks, index, final_chunk);
        let pt = cipher
            .decrypt(
                Nonce::from_slice(&nonce),
                aes_gcm::aead::Payload {
                    msg: ct.as_slice(),
                    aad: &aad,
                },
            )
            .map_err(|_| Error::Attachment("chunk authentication failed".into()))?;
        out.extend_from_slice(&pt);
    }
    if out.len() as u64 != expected_size {
        return Err(Error::Attachment("size mismatch".into()));
    }
    let actual: [u8; 32] = Sha256::digest(&out).into();
    if &actual != expected_sha256 {
        return Err(Error::Attachment("sha256 mismatch".into()));
    }
    Ok(out)
}

pub fn decode_hex16(s: &str) -> Result<[u8; 16], Error> {
    let v = decode_hex(s)?;
    v.try_into()
        .map_err(|_| Error::Attachment("bad file id".into()))
}

pub fn decode_hex8(s: &str) -> Result<[u8; 8], Error> {
    let v = decode_hex(s)?;
    v.try_into()
        .map_err(|_| Error::Attachment("bad nonce prefix".into()))
}

pub fn decode_hex32(s: &str) -> Result<[u8; 32], Error> {
    let v = decode_hex(s)?;
    v.try_into()
        .map_err(|_| Error::Attachment("bad hash".into()))
}

fn decode_hex(s: &str) -> Result<Vec<u8>, Error> {
    if s.len() % 2 != 0 {
        return Err(Error::Attachment("odd hex length".into()));
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let bytes = s.as_bytes();
    for pair in bytes.chunks(2) {
        let hi = (pair[0] as char)
            .to_digit(16)
            .ok_or_else(|| Error::Attachment("bad hex".into()))?;
        let lo = (pair[1] as char)
            .to_digit(16)
            .ok_or_else(|| Error::Attachment("bad hex".into()))?;
        out.push((hi * 16 + lo) as u8);
    }
    Ok(out)
}
