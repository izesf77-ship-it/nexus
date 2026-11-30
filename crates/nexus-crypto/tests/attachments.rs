//! Chunked attachment cryptography: tamper, reorder, truncate, metadata swap.

use nexus_crypto::attachment::{
    decode_hex16, decode_hex32, decode_hex8, decrypt_file_chunked, encrypt_file_chunked, CHUNK_SIZE,
};
use proptest::prelude::*;
use proptest::sample::Index;

fn decrypt(
    file: &nexus_crypto::attachment::ChunkedFile,
    chunks: &[Vec<u8>],
) -> Result<Vec<u8>, nexus_crypto::Error> {
    let m = &file.manifest;
    decrypt_file_chunked(
        chunks,
        &file.key,
        &decode_hex16(&m.file_id_hex).unwrap(),
        &decode_hex8(&m.nonce_prefix_hex).unwrap(),
        m.chunk_count as u32,
        &decode_hex32(&m.sha256_hex).unwrap(),
        m.size,
    )
}

#[test]
fn round_trip_sizes_around_chunk_boundaries() {
    for size in [
        0usize,
        1,
        1000,
        CHUNK_SIZE - 1,
        CHUNK_SIZE,
        CHUNK_SIZE + 1,
        3 * CHUNK_SIZE + 7,
    ] {
        let data: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
        let file = encrypt_file_chunked(&data).unwrap();
        assert_eq!(file.manifest.chunk_count as usize, file.chunks.len());
        assert_eq!(file.manifest.size as usize, size);
        let out = decrypt(&file, &file.chunks).unwrap();
        assert_eq!(out, data, "size {size}");
    }
}

#[test]
fn reordered_chunks_fail() {
    let data = vec![7u8; CHUNK_SIZE * 2 + 10];
    let file = encrypt_file_chunked(&data).unwrap();
    let mut chunks = file.chunks.clone();
    chunks.swap(0, 1);
    assert!(decrypt(&file, &chunks).is_err());
}

#[test]
fn dropped_chunk_fails() {
    let data = vec![7u8; CHUNK_SIZE * 2 + 10];
    let file = encrypt_file_chunked(&data).unwrap();
    let mut chunks = file.chunks.clone();
    chunks.remove(1);
    assert!(decrypt(&file, &chunks).is_err());
}

#[test]
fn duplicated_chunk_fails() {
    let data = vec![7u8; CHUNK_SIZE * 2 + 10];
    let file = encrypt_file_chunked(&data).unwrap();
    let mut chunks = file.chunks.clone();
    chunks[1] = chunks[0].clone();
    assert!(decrypt(&file, &chunks).is_err());
}

#[test]
fn truncated_tail_fails() {
    let data = vec![7u8; CHUNK_SIZE + 5];
    let file = encrypt_file_chunked(&data).unwrap();
    let chunks = vec![file.chunks[0].clone()];
    assert!(decrypt(&file, &chunks).is_err());
}

#[test]
fn tampered_chunk_fails() {
    let data = vec![9u8; CHUNK_SIZE + 100];
    let file = encrypt_file_chunked(&data).unwrap();
    let mut chunks = file.chunks.clone();
    let last = chunks[1].len() - 1;
    chunks[1][last] ^= 0x01;
    assert!(decrypt(&file, &chunks).is_err());
}

#[test]
fn metadata_swap_fails() {
    let a = encrypt_file_chunked(b"file A").unwrap();
    let b = encrypt_file_chunked(b"file B").unwrap();

    // Swap file id: AAD binding rejects the chunk.
    let err = decrypt_file_chunked(
        &a.chunks,
        &a.key,
        &b.file_id,
        &a.nonce_prefix,
        a.manifest.chunk_count as u32,
        &decode_hex32(&a.manifest.sha256_hex).unwrap(),
        a.manifest.size,
    );
    assert!(err.is_err());

    // Swap key.
    let err = decrypt_file_chunked(
        &a.chunks,
        &b.key,
        &a.file_id,
        &a.nonce_prefix,
        a.manifest.chunk_count as u32,
        &decode_hex32(&a.manifest.sha256_hex).unwrap(),
        a.manifest.size,
    );
    assert!(err.is_err());

    // Swap declared size.
    let err = decrypt_file_chunked(
        &a.chunks,
        &a.key,
        &a.file_id,
        &a.nonce_prefix,
        a.manifest.chunk_count as u32,
        &decode_hex32(&a.manifest.sha256_hex).unwrap(),
        a.manifest.size + 1,
    );
    assert!(err.is_err());
}

#[test]
fn different_files_use_different_keys_and_nonces() {
    let a = encrypt_file_chunked(b"same content").unwrap();
    let b = encrypt_file_chunked(b"same content").unwrap();
    assert_ne!(a.key, b.key);
    assert_ne!(a.file_id, b.file_id);
    assert_ne!(a.nonce_prefix, b.nonce_prefix);
    assert_ne!(a.chunks[0], b.chunks[0]);
}

proptest! {
    #[test]
    fn round_trip_random(data in proptest::collection::vec(any::<u8>(), 0..(CHUNK_SIZE / 8 + 17))) {
        let file = encrypt_file_chunked(&data).unwrap();
        let out = decrypt(&file, &file.chunks).unwrap();
        prop_assert_eq!(out, data);
    }

    #[test]
    fn single_byte_tamper_always_fails(
        data in proptest::collection::vec(any::<u8>(), 1..4096),
        pos in any::<Index>(),
    ) {
        let file = encrypt_file_chunked(&data).unwrap();
        let mut chunks = file.chunks.clone();
        let idx = pos.index(chunks[0].len());
        chunks[0][idx] ^= 0x80;
        prop_assert!(decrypt(&file, &chunks).is_err());
    }
}
