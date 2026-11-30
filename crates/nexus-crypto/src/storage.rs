//! Encrypted, atomic persistent state for the MLS crypto core.
//!
//! Design:
//! - OpenMLS serializes every MLS object itself; this module stores the opaque
//!   `(key, value)` bytes produced by `openmls_memory_storage::MemoryStorage`.
//!   We never invent an MLS serialization format.
//! - The whole state map is encrypted as one AEAD blob (AES-256-GCM) with a
//!   random nonce per commit and an explicit container header (magic + version)
//!   bound as AAD.
//! - Writes are atomic: temp file in the same directory, fsync, rename over the
//!   target. A crash leaves either the old or the new state, never a torn file.
//! - A single writer is enforced with an exclusive lock file; a second open of
//!   the same state fails instead of silently losing updates.
//! - Transactionality is provided by the caller (`Client`): snapshot before an
//!   MLS operation, persist after it, restore on error.

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use aes_gcm::aead::{Aead, OsRng};
use aes_gcm::{Aes256Gcm, KeyInit, Nonce};
use fs2::FileExt;
use rand_core::RngCore;
use zeroize::Zeroizing;

use crate::Error;

const MAGIC: &[u8; 4] = b"NXMS";
pub const SCHEMA_VERSION: u16 = 1;
const NONCE_LEN: usize = 12;

pub type StateMap = HashMap<Vec<u8>, Vec<u8>>;

/// A 256-bit local storage key. In production it comes from iOS Keychain /
/// Android Keystore and never touches disk in plaintext.
pub struct MasterKey(Zeroizing<[u8; 32]>);

impl MasterKey {
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, Error> {
        if bytes.len() != 32 {
            return Err(Error::Storage("master key must be 32 bytes".into()));
        }
        let mut key = [0u8; 32];
        key.copy_from_slice(bytes);
        Ok(Self(Zeroizing::new(key)))
    }

    /// Test/development helper. Production hosts must use the platform keystore.
    pub fn generate() -> Self {
        let mut key = [0u8; 32];
        let mut rng = OsRng;
        rng.fill_bytes(&mut key);
        Self(Zeroizing::new(key))
    }

    pub fn expose_for_keystore(&self) -> &[u8; 32] {
        &self.0
    }
}

pub struct PersistentState {
    path: PathBuf,
    key: MasterKey,
    // Held for the lifetime of the state: advisory exclusive lock.
    _lock: File,
    #[cfg(feature = "test-faults")]
    fail_next_commit: std::sync::atomic::AtomicBool,
}

impl PersistentState {
    /// Opens (or creates) the state file and takes an exclusive lock.
    pub fn open(path: impl AsRef<Path>, key: MasterKey) -> Result<Self, Error> {
        let path = path.as_ref().to_path_buf();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)
                    .map_err(|e| Error::Storage(format!("create state dir: {e}")))?;
            }
        }
        let lock_path = path.with_extension("lock");
        let lock = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|e| Error::Storage(format!("open lock: {e}")))?;
        lock.try_lock_exclusive()
            .map_err(|_| Error::Storage("state file is already open by another writer".into()))?;
        Ok(Self {
            path,
            key,
            _lock: lock,
            #[cfg(feature = "test-faults")]
            fail_next_commit: std::sync::atomic::AtomicBool::new(false),
        })
    }

    /// Test hook: makes the next `save` fail, to exercise rollback paths.
    #[cfg(feature = "test-faults")]
    pub fn inject_commit_failure(&self) {
        self.fail_next_commit
            .store(true, std::sync::atomic::Ordering::SeqCst);
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Loads and authenticates the state. A missing file is an empty state.
    pub fn load(&self) -> Result<StateMap, Error> {
        match std::fs::read(&self.path) {
            Ok(bytes) => decrypt_state(&self.key, &bytes),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(HashMap::new()),
            Err(e) => Err(Error::Storage(format!("read state: {e}"))),
        }
    }

    /// Encrypts and atomically replaces the state file.
    pub fn save(&self, map: &StateMap) -> Result<(), Error> {
        #[cfg(feature = "test-faults")]
        if self
            .fail_next_commit
            .swap(false, std::sync::atomic::Ordering::SeqCst)
        {
            return Err(Error::Storage("injected commit failure".into()));
        }
        let plaintext = encode_map(map);
        let bytes = encrypt_state(&self.key, &plaintext)?;
        atomic_write(&self.path, &bytes)
    }

    /// Re-encrypts the current state under a new key (key rotation).
    pub fn rekey(&mut self, new_key: MasterKey) -> Result<(), Error> {
        let map = self.load()?;
        self.save_with_key(&new_key, &map)?;
        self.key = new_key;
        Ok(())
    }

    fn save_with_key(&self, key: &MasterKey, map: &StateMap) -> Result<(), Error> {
        let plaintext = encode_map(map);
        let bytes = encrypt_state(key, &plaintext)?;
        atomic_write(&self.path, &bytes)
    }
}

fn encrypt_state(key: &MasterKey, plaintext: &[u8]) -> Result<Vec<u8>, Error> {
    let cipher = Aes256Gcm::new_from_slice(key.expose_for_keystore())
        .map_err(|e| Error::Storage(format!("cipher: {e}")))?;
    let mut nonce_bytes = [0u8; NONCE_LEN];
    let mut rng = OsRng;
    rng.fill_bytes(&mut nonce_bytes);

    let mut header = Vec::with_capacity(4 + 2);
    header.extend_from_slice(MAGIC);
    header.extend_from_slice(&SCHEMA_VERSION.to_be_bytes());

    let ciphertext = cipher
        .encrypt(
            Nonce::from_slice(&nonce_bytes),
            aes_gcm::aead::Payload {
                msg: plaintext,
                aad: &header,
            },
        )
        .map_err(|e| Error::Storage(format!("encrypt: {e}")))?;

    let mut out = header;
    out.extend_from_slice(&nonce_bytes);
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

fn decrypt_state(key: &MasterKey, bytes: &[u8]) -> Result<StateMap, Error> {
    if bytes.len() < 4 + 2 + NONCE_LEN + 16 {
        return Err(Error::Storage("state file is truncated".into()));
    }
    if &bytes[0..4] != MAGIC {
        return Err(Error::Storage("bad state magic".into()));
    }
    let version = u16::from_be_bytes([bytes[4], bytes[5]]);
    if version != SCHEMA_VERSION {
        return Err(Error::Storage(format!(
            "unsupported state schema version {version} (expected {SCHEMA_VERSION})"
        )));
    }
    let header = &bytes[0..6];
    let nonce = &bytes[6..6 + NONCE_LEN];
    let ciphertext = &bytes[6 + NONCE_LEN..];

    let cipher = Aes256Gcm::new_from_slice(key.expose_for_keystore())
        .map_err(|e| Error::Storage(format!("cipher: {e}")))?;
    let plaintext = cipher
        .decrypt(
            Nonce::from_slice(nonce),
            aes_gcm::aead::Payload {
                msg: ciphertext,
                aad: header,
            },
        )
        .map_err(|_| {
            Error::Storage("state authentication failed (corrupted or wrong key)".into())
        })?;
    decode_map(&plaintext)
}

fn encode_map(map: &StateMap) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + map.len() * 64);
    out.extend_from_slice(&(map.len() as u32).to_be_bytes());
    for (k, v) in map {
        out.extend_from_slice(&(k.len() as u32).to_be_bytes());
        out.extend_from_slice(&(v.len() as u32).to_be_bytes());
        out.extend_from_slice(k);
        out.extend_from_slice(v);
    }
    out
}

fn decode_map(bytes: &[u8]) -> Result<StateMap, Error> {
    let mut pos = 0usize;
    let read_u32 = |pos: &mut usize| -> Result<usize, Error> {
        if *pos + 4 > bytes.len() {
            return Err(Error::Storage("truncated state map".into()));
        }
        let v = u32::from_be_bytes([
            bytes[*pos],
            bytes[*pos + 1],
            bytes[*pos + 2],
            bytes[*pos + 3],
        ]);
        *pos += 4;
        Ok(v as usize)
    };
    let count = read_u32(&mut pos)?;
    let mut map = HashMap::with_capacity(count.min(4096));
    for _ in 0..count {
        let klen = read_u32(&mut pos)?;
        let vlen = read_u32(&mut pos)?;
        if pos + klen + vlen > bytes.len() {
            return Err(Error::Storage("truncated state record".into()));
        }
        let k = bytes[pos..pos + klen].to_vec();
        pos += klen;
        let v = bytes[pos..pos + vlen].to_vec();
        pos += vlen;
        map.insert(k, v);
    }
    if pos != bytes.len() {
        return Err(Error::Storage("trailing bytes in state map".into()));
    }
    Ok(map)
}

fn atomic_write(path: &Path, bytes: &[u8]) -> Result<(), Error> {
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let file_name = path.file_name().and_then(|n| n.to_str()).unwrap_or("state");
    let unique = unique_suffix();
    let tmp_path = dir.join(format!(".{file_name}.tmp.{unique}"));

    let write_result = (|| -> std::io::Result<()> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(e) = write_result {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(Error::Storage(format!("write temp state: {e}")));
    }

    if let Err(e) = replace_file(&tmp_path, path) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(Error::Storage(format!("replace state: {e}")));
    }

    // Best effort: make the rename durable too.
    #[cfg(unix)]
    {
        if let Ok(dir_file) = File::open(dir) {
            let _ = dir_file.sync_all();
        }
    }
    Ok(())
}

fn unique_suffix() -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{}-{}-{}", std::process::id(), nanos, n)
}

#[cfg(not(windows))]
fn replace_file(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::rename(src, dst)
}

/// Windows `rename` does not replace an existing file. `ReplaceFileW` does it
/// atomically and preserves the destination's attributes.
#[cfg(windows)]
fn replace_file(src: &Path, dst: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{ReplaceFileW, REPLACEFILE_WRITE_THROUGH};

    fn wide(p: &Path) -> Vec<u16> {
        p.as_os_str()
            .encode_wide()
            .chain(std::iter::once(0))
            .collect()
    }

    if !dst.exists() {
        return std::fs::rename(src, dst);
    }
    let replaced = unsafe {
        ReplaceFileW(
            wide(dst).as_ptr(),
            wide(src).as_ptr(),
            std::ptr::null(),
            REPLACEFILE_WRITE_THROUGH,
            std::ptr::null(),
            std::ptr::null(),
        )
    };
    if replaced == 0 {
        Err(std::io::Error::last_os_error())
    } else {
        Ok(())
    }
}

/// Reads a state file without taking the writer lock (for diagnostics/export).
pub fn inspect(path: impl AsRef<Path>, key: &MasterKey) -> Result<usize, Error> {
    let bytes = std::fs::read(path.as_ref()).map_err(|e| Error::Storage(format!("read: {e}")))?;
    let map = decrypt_state(key, &bytes)?;
    Ok(map.len())
}

/// Copies the state to a new path, authenticated with the same key.
pub fn export(
    path: impl AsRef<Path>,
    dest: impl AsRef<Path>,
    key: &MasterKey,
) -> Result<(), Error> {
    let mut f = File::open(path.as_ref()).map_err(|e| Error::Storage(format!("read: {e}")))?;
    let mut bytes = Vec::new();
    f.read_to_end(&mut bytes)
        .map_err(|e| Error::Storage(format!("read: {e}")))?;
    // Verify before writing an export.
    let _ = decrypt_state(key, &bytes)?;
    std::fs::write(dest.as_ref(), bytes)
        .map_err(|e| Error::Storage(format!("write export: {e}")))?;
    Ok(())
}
