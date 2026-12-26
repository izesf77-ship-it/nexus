#ifndef NEXUS_CRYPTO_H
#define NEXUS_CRYPTO_H

/*
 * NEXUS MLS crypto core — C ABI (POC, stable surface for Stage 3).
 *
 * Rules:
 *  - Every function returns 0 on success, 1 on error.
 *  - On error, call nexus_last_error() on the same thread. Copy its borrowed
 *    UTF-8 string before the next error or thread exit. Do not free it.
 *  - NexusBuf memory is owned by the caller and released with nexus_buf_free().
 *    For buffers that contain secret material (per-call media keys and call-key
 *    envelope plaintext) use nexus_secure_buf_free(), which zeroizes first.
 *  - NexusClient handles are opaque and internally serialized with a mutex.
 *  - Long-term private keys never cross this boundary. The only secret handed
 *    out is the ephemeral per-call E2EE media key
 *    (nexus_export_call_key / nexus_accept_call_key_envelope), which the
 *    platform KeyProvider needs; it must never be logged or persisted.
 *
 * Storage: nexus_client_create/open take a 32-byte key provided by the host
 * (iOS Keychain / Android Keystore). Never log or persist this key in the app.
 */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NexusBuf {
    uint8_t *ptr;
    size_t len;
} NexusBuf;

typedef struct NexusClient NexusClient;

/* In-memory client (tests only; state is lost on drop). */
int32_t nexus_client_new(const uint8_t *identity, size_t identity_len,
                         NexusClient **out);

/* Persistent client: creates the state file (fails if it already exists). */
int32_t nexus_client_create(const uint8_t *identity, size_t identity_len,
                            const uint8_t *path, size_t path_len,
                            const uint8_t *key, size_t key_len,
                            NexusClient **out);

/* Persistent client: opens an existing state file (restart/relaunch). */
int32_t nexus_client_open(const uint8_t *identity, size_t identity_len,
                          const uint8_t *path, size_t path_len,
                          const uint8_t *key, size_t key_len,
                          NexusClient **out);

void nexus_client_free(NexusClient *client);

/* Re-encrypts the state under a new 32-byte storage key. */
int32_t nexus_client_rekey(NexusClient *client, const uint8_t *key, size_t key_len);

/* Serialized KeyPackage to publish on the server. */
int32_t nexus_key_package(NexusClient *client, NexusBuf *out);

int32_t nexus_create_group(NexusClient *client, const uint8_t *group_id,
                           size_t group_id_len, uint64_t *out_epoch);

/* Returns JSON {commit, welcome, epoch}; commit goes to existing members,
 * welcome only to the new device. */
int32_t nexus_add_member(NexusClient *client, const uint8_t *group_id,
                         size_t group_id_len, const uint8_t *key_package,
                         size_t key_package_len, NexusBuf *out_json);

/* Roster with leaf indices: [{"leaf_index":3,"identity":"device-id"}]. */
int32_t nexus_member_leaves_json(NexusClient *client, const uint8_t *group_id,
                                 size_t group_id_len, NexusBuf *out_json);

/* Removes one leaf and merges the commit locally. The commit must be sent to
 * the remaining members; the removed device is out of the group immediately. */
int32_t nexus_remove_member(NexusClient *client, const uint8_t *group_id,
                            size_t group_id_len, uint32_t leaf_index,
                            NexusBuf *out_commit);

int32_t nexus_join_group(NexusClient *client, const uint8_t *group_id,
                         size_t group_id_len, const uint8_t *welcome,
                         size_t welcome_len, uint64_t *out_epoch);

int32_t nexus_encrypt(NexusClient *client, const uint8_t *group_id,
                      size_t group_id_len, const uint8_t *plaintext,
                      size_t plaintext_len, NexusBuf *out);

/* out_kind: 0 = application plaintext in out_buf, 1 = proposal, 2 = commit.
 * The caller must only ACK the server after this returns 0. */
int32_t nexus_process(NexusClient *client, const uint8_t *group_id,
                      size_t group_id_len, const uint8_t *message,
                      size_t message_len, int32_t *out_kind, NexusBuf *out_buf);

int32_t nexus_epoch(NexusClient *client, const uint8_t *group_id,
                    size_t group_id_len, uint64_t *out_epoch);

int32_t nexus_members_json(NexusClient *client, const uint8_t *group_id,
                           size_t group_id_len, NexusBuf *out_json);

/* Attachment: encrypts a file, returns ciphertext and manifest JSON. */
int32_t nexus_encrypt_file(const uint8_t *data, size_t data_len,
                           NexusBuf *out_ciphertext, NexusBuf *out_manifest_json);

/* ------------------------------------------------------------------------
 * Per-call E2EE media keys (MLS exporter).
 *
 * LiveKit's insertable-streams E2EE requires every participant to hold the
 * same media key. NEXUS derives that key locally from the MLS epoch exporter
 * (label "nexus-call-key-v1", context binds group_id + call_id + epoch +
 * member roster); the backend, LiveKit and push providers never see it.
 *
 * Integration contract, rotation, encoding of the key for the SDKs and the
 * threat model are in docs/calls/E2EE.md.
 *
 * `epoch_or_null` is NULL to accept the group's current MLS epoch, or a pointer
 * to the epoch confirmed for the call; a mismatch fails, which is how stale
 * keys are rejected. These functions return 0/1 like the rest of the ABI.
 */

/* Exports the 32-byte call key from the current MLS epoch. Fails if the group
 * is unknown, has no confirmed peer yet, the device was removed, or the key was
 * retired. Release out_key with nexus_secure_buf_free(). */
int32_t nexus_export_call_key(NexusClient *client,
                              const uint8_t *group_id, size_t group_id_len,
                              const uint8_t *call_id, size_t call_id_len,
                              const uint64_t *epoch_or_null,
                              NexusBuf *out_key, uint64_t *out_epoch);

/* Builds the v1 call-key envelope to deliver as the plaintext of an MLS
 * application message (nexus_encrypt on the sender, nexus_process on the
 * receiver). The envelope is encrypted by MLS; the server never sees it in
 * plaintext. Release with nexus_secure_buf_free(). */
int32_t nexus_call_key_envelope(NexusClient *client,
                                const uint8_t *group_id, size_t group_id_len,
                                const uint8_t *call_id, size_t call_id_len,
                                const uint64_t *epoch_or_null,
                                NexusBuf *out_envelope);

/* Verifies a call-key envelope received as MLS application-message plaintext.
 * Fails closed unless call/group/epoch/roster and the confirmation tag match
 * this device's own derivation. Writes the verified key + epoch; release
 * out_key with nexus_secure_buf_free(). */
int32_t nexus_accept_call_key_envelope(NexusClient *client,
                                       const uint8_t *group_id, size_t group_id_len,
                                       const uint8_t *call_id, size_t call_id_len,
                                       const uint8_t *envelope, size_t envelope_len,
                                       NexusBuf *out_key, uint64_t *out_epoch);

/* Call ended: never derive or accept a key for this call id again. Idempotent;
 * call on every terminal transition. */
int32_t nexus_retire_call_key(NexusClient *client, const uint8_t *call_id,
                              size_t call_id_len);

/* Platform cryptography.
 *
 * iOS gets these three from CryptoKit. Android has no CryptoKit, so the same
 * primitives come from here and both platforms derive identical bytes for the
 * same seed or recovery key. */

/* 32-byte Ed25519 public key for a 32-byte seed. */
int32_t nexus_ed25519_public(const uint8_t *seed, size_t seed_len,
                             NexusBuf *out_pubkey);

/* 64-byte Ed25519 signature over `message`. */
int32_t nexus_ed25519_sign(const uint8_t *seed, size_t seed_len,
                           const uint8_t *message, size_t message_len,
                           NexusBuf *out_signature);

/* HKDF-SHA256; `out_len` is capped at 8160 bytes. */
int32_t nexus_hkdf_sha256(const uint8_t *ikm, size_t ikm_len,
                          const uint8_t *salt, size_t salt_len,
                          const uint8_t *info, size_t info_len,
                          size_t out_len, NexusBuf *out_key);

/* SHA-256; 32 bytes out. */
int32_t nexus_sha256(const uint8_t *data, size_t data_len,
                     NexusBuf *out_digest);

/* ChaCha20-Poly1305 seal. Writes ciphertext || tag (16-byte tag), the exact
 * layout CryptoKit's ChaChaPoly produces, so an escrow sealed on either
 * platform opens on the other. */
int32_t nexus_chacha20poly1305_seal(const uint8_t *key, size_t key_len,
                                    const uint8_t *nonce, size_t nonce_len,
                                    const uint8_t *aad, size_t aad_len,
                                    const uint8_t *plaintext, size_t plaintext_len,
                                    NexusBuf *out_sealed);

/* ChaCha20-Poly1305 open of ciphertext || tag. Non-zero means the box is not
 * authentic under this key, nonce and AAD. */
int32_t nexus_chacha20poly1305_open(const uint8_t *key, size_t key_len,
                                    const uint8_t *nonce, size_t nonce_len,
                                    const uint8_t *aad, size_t aad_len,
                                    const uint8_t *sealed, size_t sealed_len,
                                    NexusBuf *out_plaintext);

void nexus_buf_free(NexusBuf buf);

/* Zeroizes the buffer contents, then frees it. Use for call keys and call-key
 * envelope plaintext instead of nexus_buf_free(). */
void nexus_secure_buf_free(NexusBuf buf);

/* Last error for the current thread; do not free. */
const char *nexus_last_error(void);

#ifdef __cplusplus
}
#endif


/* AES-256-GCM for NXMF media blocks. `nonce` is 12 bytes; the output is
 * `nonce || ciphertext || tag`, the same layout CryptoKit's `combined` uses.
 * `nexus_aes256gcm_open` takes that combined box and returns the plaintext. */
int32_t nexus_aes256gcm_seal(const uint8_t *key, size_t key_len,
                             const uint8_t *nonce, size_t nonce_len,
                             const uint8_t *aad, size_t aad_len,
                             const uint8_t *plaintext, size_t plaintext_len,
                             NexusBuf *out);

int32_t nexus_aes256gcm_open(const uint8_t *key, size_t key_len,
                             const uint8_t *aad, size_t aad_len,
                             const uint8_t *sealed, size_t sealed_len,
                             NexusBuf *out);

#endif /* NEXUS_CRYPTO_H */
