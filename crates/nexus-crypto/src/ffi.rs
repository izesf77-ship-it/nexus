//! C ABI for Swift/Kotlin. Handles are opaque; no long-term private key
//! material is ever exposed. The one deliberate exception is the per-call
//! E2EE media key (`nexus_export_call_key`): the platform frame cryptor /
//! LiveKit KeyProvider must receive those 32 bytes to encrypt media, so they
//! are handed to the host on explicit request and never persisted or logged by
//! this library. Every function returns 0 on success and 1 on error; the
//! message is available through `nexus_last_error`.
//!
//! NOTE: this ABI is a POC. It is intentionally small; a production binding
//! should be generated (UniFFI) and audited.

use std::cell::RefCell;
use std::ffi::{c_char, CString};
use std::sync::Mutex;

use crate::{attachment, Client, Processed};

#[repr(C)]
pub struct NexusBuf {
    pub ptr: *mut u8,
    pub len: usize,
}

#[repr(C)]
pub struct NexusClient {
    inner: Mutex<Client>,
}

thread_local! {
    // The FFI caller reads diagnostics after the failing call returns.
    // A process-wide lock cannot isolate two calls on different threads.
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::default());
}

fn set_error(msg: impl Into<String>) -> i32 {
    let text: String = msg.into();
    LAST_ERROR.with(|slot| {
        slot.replace(CString::new(text).unwrap_or_default());
    });
    1
}

fn to_buf(mut bytes: Vec<u8>) -> NexusBuf {
    let buf = NexusBuf {
        ptr: bytes.as_mut_ptr(),
        len: bytes.len(),
    };
    std::mem::forget(bytes);
    buf
}

unsafe fn slice<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(ptr, len)
    }
}

/// Borrowed until the next error on this thread or thread exit. Copy before
/// leaving the calling thread. Reading the same error does not allocate.
#[no_mangle]
pub extern "C" fn nexus_last_error() -> *const c_char {
    LAST_ERROR.with(|slot| slot.borrow().as_ptr())
}

/// Creates a persistent device. `path` is a UTF-8 file path, `key` is the
/// 32-byte storage key obtained from Keychain/Keystore by the host.
#[no_mangle]
/// # Safety
/// `identity`, `path` and `key` must point to readable buffers of the
/// given lengths, and `key` must be exactly 32 bytes. `out` must be a valid,
/// writable pointer. The returned handle must be released with
/// [`nexus_client_free`].
pub unsafe extern "C" fn nexus_client_create(
    identity: *const u8,
    identity_len: usize,
    path: *const u8,
    path_len: usize,
    key: *const u8,
    key_len: usize,
    out: *mut *mut NexusClient,
) -> i32 {
    if out.is_null() {
        return set_error("null out pointer");
    }
    let path = match std::str::from_utf8(slice(path, path_len)) {
        Ok(p) => p,
        Err(_) => return set_error("state path is not valid UTF-8"),
    };
    match Client::create(slice(identity, identity_len), path, slice(key, key_len)) {
        Ok(client) => {
            *out = Box::into_raw(Box::new(NexusClient {
                inner: Mutex::new(client),
            }));
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

/// Opens an existing persistent device (restart / app relaunch).
#[no_mangle]
/// # Safety
/// `identity`, `path` and `key` must point to readable buffers of the
/// given lengths, and `key` must be exactly 32 bytes. `out` must be a valid,
/// writable pointer. The returned handle must be released with
/// [`nexus_client_free`].
pub unsafe extern "C" fn nexus_client_open(
    identity: *const u8,
    identity_len: usize,
    path: *const u8,
    path_len: usize,
    key: *const u8,
    key_len: usize,
    out: *mut *mut NexusClient,
) -> i32 {
    if out.is_null() {
        return set_error("null out pointer");
    }
    let path = match std::str::from_utf8(slice(path, path_len)) {
        Ok(p) => p,
        Err(_) => return set_error("state path is not valid UTF-8"),
    };
    match Client::open(slice(identity, identity_len), path, slice(key, key_len)) {
        Ok(client) => {
            *out = Box::into_raw(Box::new(NexusClient {
                inner: Mutex::new(client),
            }));
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

/// Rotates the storage key (re-encrypts the state file).
#[no_mangle]
/// # Safety
/// `client` must be a live handle from this library. `key` must point to
/// 32 readable bytes.
pub unsafe extern "C" fn nexus_client_rekey(
    client: *mut NexusClient,
    key: *const u8,
    key_len: usize,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.rekey(slice(key, key_len)) {
        Ok(()) => 0,
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `client` must be a live handle. `group_id` must be readable for
/// `group_id_len` bytes and `out_epoch` must be writable.
pub unsafe extern "C" fn nexus_epoch(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    out_epoch: *mut u64,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.epoch(slice(group_id, group_id_len)) {
        Ok(epoch) => {
            if !out_epoch.is_null() {
                *out_epoch = epoch;
            }
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

/// Serialized member list (JSON): `[{leaf_index, identity, signature_key}]`.
///
/// `identity` and `signature_key` are JSON arrays of raw bytes (serde's
/// default `Vec<u8>` encoding), NOT base64 or lossy strings: the identity is
/// the exact credential content, so the host can validate UTF-8 itself and
/// reject a malformed identity instead of silently repairing it. This shape is
/// a frozen wire contract for installed mobile clients — the Swift
/// `CryptoBridge.parseRosterJSON` strict parser and its tests pin it. Product
/// code should keep using this endpoint for rosters; prefer
/// [`nexus_member_leaves_json`] only where a leaf index is needed on a platform
/// that cannot decode byte arrays.
#[no_mangle]
/// # Safety
/// `client` must be a live handle. `group_id` must be readable for
/// `group_id_len` bytes and `out_json` must be writable. The returned buffer
/// must be released with [`nexus_buf_free`].
pub unsafe extern "C" fn nexus_members_json(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    out_json: *mut NexusBuf,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.members(slice(group_id, group_id_len)) {
        Ok(members) => match serde_json::to_vec(&members) {
            Ok(json) => {
                *out_json = to_buf(json);
                0
            }
            Err(e) => set_error(e.to_string()),
        },
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `identity` must be readable for `identity_len` bytes and `out` must be a
/// valid, writable pointer. The returned handle must be released with
/// [`nexus_client_free`].
pub unsafe extern "C" fn nexus_client_new(
    identity: *const u8,
    identity_len: usize,
    out: *mut *mut NexusClient,
) -> i32 {
    if out.is_null() {
        return set_error("null out pointer");
    }
    let id = slice(identity, identity_len);
    match Client::new(id) {
        Ok(client) => {
            *out = Box::into_raw(Box::new(NexusClient {
                inner: Mutex::new(client),
            }));
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `client` must be null or a handle returned by this library that has not
/// already been freed. Freeing the same handle twice is undefined behaviour.
pub unsafe extern "C" fn nexus_client_free(client: *mut NexusClient) {
    if !client.is_null() {
        drop(Box::from_raw(client));
    }
}

#[no_mangle]
/// # Safety
/// `client` must be a live handle and `out` must be writable. The returned
/// buffer must be released with [`nexus_buf_free`].
pub unsafe extern "C" fn nexus_key_package(client: *mut NexusClient, out: *mut NexusBuf) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.key_package() {
        Ok(bytes) => {
            *out = to_buf(bytes);
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `client` must be a live handle. `group_id` must be readable for
/// `group_id_len` bytes and `out_epoch` must be writable.
pub unsafe extern "C" fn nexus_create_group(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    out_epoch: *mut u64,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.create_group(slice(group_id, group_id_len)) {
        Ok(epoch) => {
            if !out_epoch.is_null() {
                *out_epoch = epoch;
            }
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `client` must be a live handle. `group_id` and `key_package` must be
/// readable for their given lengths and `out_json` must be writable. The
/// returned buffer must be released with [`nexus_buf_free`].
pub unsafe extern "C" fn nexus_add_member(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    key_package: *const u8,
    key_package_len: usize,
    out_json: *mut NexusBuf,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.add_member(
        slice(group_id, group_id_len),
        slice(key_package, key_package_len),
    ) {
        Ok(result) => match serde_json::to_vec(&result) {
            Ok(json) => {
                *out_json = to_buf(json);
                0
            }
            Err(e) => set_error(e.to_string()),
        },
        Err(e) => set_error(e.to_string()),
    }
}

/// Same roster as `nexus_members_json`, but with the leaf index that removal
/// needs: `[{leaf_index, identity}]` with `identity` as a string.
///
/// WARNING: the identity string goes through `String::from_utf8_lossy`, so
/// invalid UTF-8 is replaced by U+FFFD and becomes indistinguishable from a
/// real id. This endpoint is therefore unsuitable for strict validation: read
/// rosters from [`nexus_members_json`] (lossless byte arrays) and only use this
/// one for legacy callers that need `leaf_index` without the raw identity.
/// Kept separate so the existing ABI (a plain array of identities) does not
/// change shape under older clients.
#[no_mangle]
/// # Safety
/// `client` must be a live handle and `group_id` must be readable for its
/// given length; `out_json` must be writable.
pub unsafe extern "C" fn nexus_member_leaves_json(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    out_json: *mut NexusBuf,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.members(slice(group_id, group_id_len)) {
        Ok(members) => {
            let rows: Vec<serde_json::Value> = members
                .into_iter()
                .map(|m| {
                    serde_json::json!({
                        "leaf_index": m.leaf_index,
                        "identity": String::from_utf8_lossy(&m.identity),
                    })
                })
                .collect();
            match serde_json::to_vec(&rows) {
                Ok(json) => {
                    *out_json = to_buf(json);
                    0
                }
                Err(e) => set_error(e.to_string()),
            }
        }
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `client` must be a live handle, `group_id` must be readable for its given
/// length and `out_commit` must be writable. `leaf_index` comes from
/// `nexus_members_json`, which is the only place leaves are enumerated.
pub unsafe extern "C" fn nexus_remove_member(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    leaf_index: u32,
    out_commit: *mut NexusBuf,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.remove_member(slice(group_id, group_id_len), leaf_index) {
        Ok(commit) => {
            *out_commit = to_buf(commit);
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `client` must be a live handle. `group_id` and `welcome` must be readable
/// for their given lengths and `out_epoch` must be writable.
pub unsafe extern "C" fn nexus_join_group(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    welcome: *const u8,
    welcome_len: usize,
    out_epoch: *mut u64,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.join_group(slice(group_id, group_id_len), slice(welcome, welcome_len)) {
        Ok(epoch) => {
            if !out_epoch.is_null() {
                *out_epoch = epoch;
            }
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `client` must be a live handle. `group_id` and `plaintext` must be
/// readable for their given lengths and `out` must be writable. The returned
/// buffer must be released with [`nexus_buf_free`].
pub unsafe extern "C" fn nexus_encrypt(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    plaintext: *const u8,
    plaintext_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.encrypt(
        slice(group_id, group_id_len),
        slice(plaintext, plaintext_len),
    ) {
        Ok(bytes) => {
            *out = to_buf(bytes);
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

/// out_kind: 0 = application (out_buf has plaintext), 1 = proposal, 2 = commit.
#[no_mangle]
/// # Safety
/// `client` must be a live handle. `group_id` and `message` must be readable
/// for their given lengths, and `out_kind` and `out_buf` must be writable. The
/// returned buffer must be released with [`nexus_buf_free`].
pub unsafe extern "C" fn nexus_process(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    message: *const u8,
    message_len: usize,
    out_kind: *mut i32,
    out_buf: *mut NexusBuf,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.process(slice(group_id, group_id_len), slice(message, message_len)) {
        Ok(processed) => {
            let (kind, bytes) = match processed {
                Processed::Application(data) => (0, data),
                Processed::Proposal => (1, Vec::new()),
                Processed::Commit { .. } => (2, Vec::new()),
            };
            if !out_kind.is_null() {
                *out_kind = kind;
            }
            *out_buf = to_buf(bytes);
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `data` must be readable for `data_len` bytes. `out_ciphertext` and
/// `out_manifest_json` must be writable; both returned buffers must be released
/// with [`nexus_buf_free`].
pub unsafe extern "C" fn nexus_encrypt_file(
    data: *const u8,
    data_len: usize,
    out_ciphertext: *mut NexusBuf,
    out_manifest_json: *mut NexusBuf,
) -> i32 {
    match attachment::encrypt_file(slice(data, data_len)) {
        Ok(enc) => match serde_json::to_vec(&enc.manifest()) {
            Ok(json) => {
                *out_ciphertext = to_buf(enc.ciphertext);
                *out_manifest_json = to_buf(json);
                0
            }
            Err(e) => set_error(e.to_string()),
        },
        Err(e) => set_error(e.to_string()),
    }
}

// MARK: - Per-call E2EE media keys (MLS exporter)
//
// LiveKit's insertable-streams E2EE needs the participants to hold the same
// media key; the key is never minted by the server. These four calls are the
// whole contract between the MLS layer and the platform KeyProvider:
//
//   A. `nexus_export_call_key`      -> local 32-byte key + epoch (ready for the
//                                      KeyProvider *before* connecting)
//   B. `nexus_call_key_envelope`    -> envelope to send over the existing MLS
//                                      application-message channel
//   C. `nexus_accept_call_key_envelope` -> verify the peer's envelope and get
//                                      the same key; fails closed on mismatch
//   D. `nexus_retire_call_key`      -> call ended: never derive that key again
//
// The epoch argument is a pointer so that "accept whatever the group is at" is
// representable: pass NULL, or a pointer to the epoch the caller expects. See
// docs/calls/E2EE.md for the full integration contract and threat model.

/// Exports the per-call E2EE media key from the current MLS epoch.
///
/// Writes exactly 32 key bytes into `out_key` and (if `out_epoch` is non-null)
/// the MLS epoch the key belongs to. Pass `epoch_or_null = NULL` to accept the
/// group's current epoch, or point it at the epoch that was confirmed for the
/// call; a mismatch fails, which is how a stale key is rejected after
/// membership/epoch changes.
///
/// Fails when the MLS group is unknown, has no confirmed call peer yet, the
/// device was removed, or the call's key was already retired. Always release
/// `out_key` with [`nexus_secure_buf_free`].
#[no_mangle]
/// # Safety
/// `client` must be a live handle from this library. `group_id` and `call_id`
/// must point to readable buffers of the given lengths. `epoch_or_null` must be
/// NULL or point to a readable `uint64_t`. `out_key` and `out_epoch` must be
/// valid writable pointers (`out_epoch` may be NULL). The returned buffer must
/// be released with [`nexus_secure_buf_free`].
pub unsafe extern "C" fn nexus_export_call_key(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    call_id: *const u8,
    call_id_len: usize,
    epoch_or_null: *const u64,
    out_key: *mut NexusBuf,
    out_epoch: *mut u64,
) -> i32 {
    if out_key.is_null() {
        return set_error("null out_key pointer");
    }
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let expected_epoch = if epoch_or_null.is_null() {
        None
    } else {
        Some(*epoch_or_null)
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.export_call_key(
        slice(group_id, group_id_len),
        slice(call_id, call_id_len),
        expected_epoch,
    ) {
        Ok(key) => {
            *out_key = to_buf(key.key_bytes().to_vec());
            if !out_epoch.is_null() {
                *out_epoch = key.epoch();
            }
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

/// Builds the v1 call-key envelope that must be delivered as the plaintext of
/// an MLS application message (`nexus_encrypt` on the sender). The envelope is
/// therefore encrypted and integrity-protected by MLS; the server only ever
/// sees the MLS ciphertext of the chat group.
///
/// Uses the same derivation and epoch/usage validation as
/// [`nexus_export_call_key`]. The envelope contains the 32-byte key plus a
/// confirmation tag; a receiver MUST verify it with
/// [`nexus_accept_call_key_envelope`] and never adopt its key otherwise.
#[no_mangle]
/// # Safety
/// `client` must be a live handle from this library. `group_id` and `call_id`
/// must point to readable buffers of the given lengths. `epoch_or_null` must be
/// NULL or point to a readable `uint64_t`. `out_envelope` must be a valid
/// writable pointer; the returned buffer must be released with
/// [`nexus_secure_buf_free`].
pub unsafe extern "C" fn nexus_call_key_envelope(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    call_id: *const u8,
    call_id_len: usize,
    epoch_or_null: *const u64,
    out_envelope: *mut NexusBuf,
) -> i32 {
    if out_envelope.is_null() {
        return set_error("null out_envelope pointer");
    }
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let expected_epoch = if epoch_or_null.is_null() {
        None
    } else {
        Some(*epoch_or_null)
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.call_key_envelope(
        slice(group_id, group_id_len),
        slice(call_id, call_id_len),
        expected_epoch,
    ) {
        Ok(envelope) => {
            *out_envelope = to_buf(envelope);
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

/// Verifies a call-key envelope received as the plaintext of an MLS application
/// message (`nexus_process`). On success writes the verified 32-byte key and
/// its epoch; the key equals the locally derived key, never merely the bytes
/// that were in the envelope.
///
/// Fails closed when the envelope is malformed, references another
/// call/group/epoch/roster, has a bad confirmation tag, or the key was retired.
/// Always release `out_key` with [`nexus_secure_buf_free`].
#[no_mangle]
/// # Safety
/// `client` must be a live handle from this library. `group_id`, `call_id` and
/// `envelope` must point to readable buffers of their given lengths.
/// `out_key` and `out_epoch` must be valid writable pointers (`out_epoch` may
/// be NULL). The returned buffer must be released with
/// [`nexus_secure_buf_free`].
pub unsafe extern "C" fn nexus_accept_call_key_envelope(
    client: *mut NexusClient,
    group_id: *const u8,
    group_id_len: usize,
    call_id: *const u8,
    call_id_len: usize,
    envelope: *const u8,
    envelope_len: usize,
    out_key: *mut NexusBuf,
    out_epoch: *mut u64,
) -> i32 {
    if out_key.is_null() {
        return set_error("null out_key pointer");
    }
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.accept_call_key_envelope(
        slice(group_id, group_id_len),
        slice(call_id, call_id_len),
        slice(envelope, envelope_len),
    ) {
        Ok(key) => {
            *out_key = to_buf(key.key_bytes().to_vec());
            if !out_epoch.is_null() {
                *out_epoch = key.epoch();
            }
            0
        }
        Err(e) => set_error(e.to_string()),
    }
}

/// Marks the call key as used. Call this exactly once per call on every
/// terminal transition (hangup / reject / cancel / timeout / failed). After it,
/// any further export/accept for this `call_id` fails: one E2EE key never
/// outlives its call. Idempotent.
#[no_mangle]
/// # Safety
/// `client` must be a live handle from this library. `call_id` must point to
/// `call_id_len` readable bytes.
pub unsafe extern "C" fn nexus_retire_call_key(
    client: *mut NexusClient,
    call_id: *const u8,
    call_id_len: usize,
) -> i32 {
    let Some(c) = client.as_ref() else {
        return set_error("null client");
    };
    let mut guard = c.inner.lock().unwrap();
    match guard.retire_call_key(slice(call_id, call_id_len)) {
        Ok(()) => 0,
        Err(e) => set_error(e.to_string()),
    }
}

#[no_mangle]
/// # Safety
/// `buf` must be a buffer returned by this library and not yet freed. Any
/// other pointer, including one already passed to this function, is undefined
/// behaviour.
pub unsafe extern "C" fn nexus_buf_free(buf: NexusBuf) {
    if !buf.ptr.is_null() {
        drop(Vec::from_raw_parts(buf.ptr, buf.len, buf.len));
    }
}

/// Like [`nexus_buf_free`], but zeroizes the buffer first. Use this for the
/// 32-byte call key and for call-key envelope plaintext: both contain secret
/// material and must not be left in freed heap memory (where they could end up
/// in a crash dump or a heap snapshot).
#[no_mangle]
/// # Safety
/// `buf` must be a buffer returned by this library and not yet freed. Any
/// other pointer, including one already passed to this function, is undefined
/// behaviour.
pub unsafe extern "C" fn nexus_secure_buf_free(buf: NexusBuf) {
    use zeroize::Zeroize;
    if !buf.ptr.is_null() {
        let mut vec = Vec::from_raw_parts(buf.ptr, buf.len, buf.len);
        vec.as_mut_slice().zeroize();
        drop(vec);
    }
}

// MARK: - Platform cryptography
//
// iOS signs the device certificate with CryptoKit and derives the recovery
// secret with CryptoKit's HKDF. Android has no CryptoKit, so the same three
// primitives are exposed here rather than reimplemented in Kotlin: the
// derivation must be byte-identical on both platforms, otherwise one and the
// same recovery key would unlock two different accounts.

use ed25519_dalek::{Signer, SigningKey};
use hkdf::Hkdf;
use sha2::{Digest, Sha256};

/// Writes the 32-byte Ed25519 public key belonging to `seed`.
#[no_mangle]
/// # Safety
/// `seed` must point to 32 readable bytes; `out` must be a valid pointer.
pub unsafe extern "C" fn nexus_ed25519_public(
    seed: *const u8,
    seed_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    let seed = slice(seed, seed_len);
    let Ok(seed) = <[u8; 32]>::try_from(seed) else {
        return set_error("ed25519: seed must be 32 bytes");
    };
    let key = SigningKey::from_bytes(&seed);
    *out = to_buf(key.verifying_key().to_bytes().to_vec());
    0
}

/// Signs `msg` with the Ed25519 key derived from `seed`; writes 64 bytes.
#[no_mangle]
/// # Safety
/// `seed` must point to 32 readable bytes, `msg` to `msg_len` bytes, and `out`
/// to a valid pointer.
pub unsafe extern "C" fn nexus_ed25519_sign(
    seed: *const u8,
    seed_len: usize,
    msg: *const u8,
    msg_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    let seed = slice(seed, seed_len);
    let Ok(seed) = <[u8; 32]>::try_from(seed) else {
        return set_error("ed25519: seed must be 32 bytes");
    };
    let message = slice(msg, msg_len);
    let key = SigningKey::from_bytes(&seed);
    *out = to_buf(key.sign(message).to_bytes().to_vec());
    0
}

/// HKDF-SHA256, the derivation behind `auth_secret` and `escrow_key`.
#[no_mangle]
/// # Safety
/// All pointers must be valid for their stated lengths; `out` must be a valid
/// pointer. `out_len` is capped at 8160 bytes, the HKDF limit for SHA-256.
pub unsafe extern "C" fn nexus_hkdf_sha256(
    ikm: *const u8,
    ikm_len: usize,
    salt: *const u8,
    salt_len: usize,
    info: *const u8,
    info_len: usize,
    out_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    let ikm = slice(ikm, ikm_len);
    let salt = slice(salt, salt_len);
    let info = slice(info, info_len);
    if out_len == 0 || out_len > 8160 {
        return set_error("hkdf: output length out of range");
    }
    let hk = Hkdf::<Sha256>::new(Some(salt), ikm);
    let mut okm = vec![0u8; out_len];
    if hk.expand(info, &mut okm).is_err() {
        return set_error("hkdf: expand failed");
    }
    *out = to_buf(okm);
    0
}

/// SHA-256 of `data`; 32 bytes out.
#[no_mangle]
/// # Safety
/// `data` must be readable for `len` bytes; `out` must be a valid pointer.
pub unsafe extern "C" fn nexus_sha256(data: *const u8, len: usize, out: *mut NexusBuf) -> i32 {
    let input = slice(data, len);
    *out = to_buf(Sha256::digest(input).to_vec());
    0
}

// MARK: - Recovery escrow

/// ChaCha20-Poly1305 seal, the exact construction CryptoKit calls
/// `ChaChaPoly.seal`. Writes `ciphertext ‖ tag` (16-byte tag at the end), which
/// is the layout the iOS client has always sent to the server.
#[no_mangle]
/// # Safety
/// `key` must point to 32 bytes, `nonce` to 12, `aad`/`plaintext` to their
/// stated lengths, and `out` to a valid pointer.
pub unsafe extern "C" fn nexus_chacha20poly1305_seal(
    key: *const u8,
    key_len: usize,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    plaintext: *const u8,
    plaintext_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    use chacha20poly1305::aead::{Aead, Payload};
    use chacha20poly1305::{ChaCha20Poly1305, KeyInit, Nonce};

    let key = slice(key, key_len);
    let nonce_bytes = slice(nonce, nonce_len);
    let Ok(key) = <[u8; 32]>::try_from(key) else {
        return set_error("chacha20poly1305: key must be 32 bytes");
    };
    let Ok(nonce_bytes) = <[u8; 12]>::try_from(nonce_bytes) else {
        return set_error("chacha20poly1305: nonce must be 12 bytes");
    };
    let cipher = ChaCha20Poly1305::new((&key).into());
    let payload = Payload {
        msg: slice(plaintext, plaintext_len),
        aad: slice(aad, aad_len),
    };
    match cipher.encrypt(Nonce::from_slice(&nonce_bytes), payload) {
        Ok(sealed) => {
            *out = to_buf(sealed);
            0
        }
        Err(_) => set_error("chacha20poly1305: seal failed"),
    }
}

/// ChaCha20-Poly1305 open of `ciphertext ‖ tag`. A wrong key, a tampered byte or
/// a mismatched AAD all fail here, which is why the caller must treat any
/// non-zero return as "this escrow is not ours".
#[no_mangle]
/// # Safety
/// `key` must point to 32 bytes, `nonce` to 12, `sealed` to `sealed_len` bytes
/// (at least 16 of them the tag), and `out` to a valid pointer.
pub unsafe extern "C" fn nexus_chacha20poly1305_open(
    key: *const u8,
    key_len: usize,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    sealed: *const u8,
    sealed_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    use chacha20poly1305::aead::{Aead, Payload};
    use chacha20poly1305::{ChaCha20Poly1305, KeyInit, Nonce};

    let key = slice(key, key_len);
    let nonce_bytes = slice(nonce, nonce_len);
    let Ok(key) = <[u8; 32]>::try_from(key) else {
        return set_error("chacha20poly1305: key must be 32 bytes");
    };
    let Ok(nonce_bytes) = <[u8; 12]>::try_from(nonce_bytes) else {
        return set_error("chacha20poly1305: nonce must be 12 bytes");
    };
    let sealed = slice(sealed, sealed_len);
    if sealed.len() < 16 {
        return set_error("chacha20poly1305: sealed box shorter than the tag");
    }
    let cipher = ChaCha20Poly1305::new((&key).into());
    let payload = Payload {
        msg: sealed,
        aad: slice(aad, aad_len),
    };
    match cipher.decrypt(Nonce::from_slice(&nonce_bytes), payload) {
        Ok(plaintext) => {
            *out = to_buf(plaintext);
            0
        }
        Err(_) => set_error("chacha20poly1305: authentication failed"),
    }
}

// ---------------------------------------------------------------------------
// AES-256-GCM for media blocks
// ---------------------------------------------------------------------------
//
// iOS seals media blocks with CryptoKit; Android has no AES-GCM in its Swift
// stdlib, so the same primitive comes from the crate that already links on both
// platforms. The output layout is CryptoKit's `combined`: nonce ‖ ciphertext ‖
// tag, which is exactly what NXMF v1 stores inside each block frame. Keeping
// one implementation on the Android side removes the risk of two formats
// drifting apart the first time a block is sealed on one device and opened on
// another.

/// AES-256-GCM seal. `nonce` is 12 bytes, output is `nonce ‖ ciphertext ‖ tag`.
#[no_mangle]
/// # Safety
/// `key` must point to 32 bytes, `nonce` to 12, `plaintext` to
/// `plaintext_len` bytes and `out` to a valid pointer.
pub unsafe extern "C" fn nexus_aes256gcm_seal(
    key: *const u8,
    key_len: usize,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    plaintext: *const u8,
    plaintext_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    use aes_gcm::aead::{Aead, Payload};
    use aes_gcm::{Aes256Gcm, KeyInit, Nonce};

    if out.is_null() {
        return set_error("aes256gcm: null out pointer");
    }
    let Ok(key) = <[u8; 32]>::try_from(slice(key, key_len)) else {
        return set_error("aes256gcm: key must be 32 bytes");
    };
    let Ok(nonce_bytes) = <[u8; 12]>::try_from(slice(nonce, nonce_len)) else {
        return set_error("aes256gcm: nonce must be 12 bytes");
    };
    let cipher = Aes256Gcm::new((&key).into());
    let payload = Payload {
        msg: slice(plaintext, plaintext_len),
        aad: slice(aad, aad_len),
    };
    match cipher.encrypt(Nonce::from_slice(&nonce_bytes), payload) {
        Ok(sealed) => {
            let mut combined = Vec::with_capacity(12 + sealed.len());
            combined.extend_from_slice(&nonce_bytes);
            combined.extend_from_slice(&sealed);
            *out = to_buf(combined);
            0
        }
        Err(_) => set_error("aes256gcm: seal failed"),
    }
}

/// AES-256-GCM open of `nonce ‖ ciphertext ‖ tag`.
#[no_mangle]
/// # Safety
/// `key` must point to 32 bytes, `sealed` to `sealed_len` bytes (at least 28)
/// and `out` to a valid pointer.
pub unsafe extern "C" fn nexus_aes256gcm_open(
    key: *const u8,
    key_len: usize,
    aad: *const u8,
    aad_len: usize,
    sealed: *const u8,
    sealed_len: usize,
    out: *mut NexusBuf,
) -> i32 {
    use aes_gcm::aead::{Aead, Payload};
    use aes_gcm::{Aes256Gcm, KeyInit, Nonce};

    if out.is_null() {
        return set_error("aes256gcm: null out pointer");
    }
    let Ok(key) = <[u8; 32]>::try_from(slice(key, key_len)) else {
        return set_error("aes256gcm: key must be 32 bytes");
    };
    let sealed = slice(sealed, sealed_len);
    if sealed.len() < 12 + 16 {
        return set_error("aes256gcm: sealed box shorter than nonce and tag");
    }
    let (nonce_bytes, ciphertext) = sealed.split_at(12);
    let cipher = Aes256Gcm::new((&key).into());
    let payload = Payload {
        msg: ciphertext,
        aad: slice(aad, aad_len),
    };
    match cipher.decrypt(Nonce::from_slice(nonce_bytes), payload) {
        Ok(plaintext) => {
            *out = to_buf(plaintext);
            0
        }
        Err(_) => set_error("aes256gcm: authentication failed"),
    }
}
