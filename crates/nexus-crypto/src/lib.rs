//! NEXUS MLS crypto core.
//!
//! High-level, mobile-friendly wrapper around OpenMLS 0.9.x with an encrypted,
//! atomic persistent state (see `storage.rs`). The public API never returns
//! private key material: callers only see serialized KeyPackages, Welcome/
//! Commit/Application messages and group metadata.
//!
//! Transactional model: every mutating operation snapshots the storage, runs
//! the MLS operation, persists the new state and only then returns the result.
//! If persistence fails, the in-memory state and the group are rolled back, so
//! the caller must not acknowledge or send anything.

use std::collections::HashMap;
use std::path::Path;

use openmls::prelude::tls_codec::{Deserialize, Serialize};
use openmls::prelude::*;
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;
use openmls_traits::types::SignatureScheme;
use thiserror::Error;

pub mod attachment;
pub mod call;
pub mod desktop_calls;
pub mod direct_rekey;
pub mod ffi;
pub mod storage;

pub const CIPHERSUITE: Ciphersuite = Ciphersuite::MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519;

/// Reserved application metadata key inside the opaque state map.
const META_KEY: &[u8] = b"nexus.meta.v1";
const META_VERSION: u8 = 1;

#[derive(Debug, Error)]
pub enum Error {
    #[error("mls: {0}")]
    Mls(String),
    #[error("storage: {0}")]
    Storage(String),
    #[error("unknown group")]
    UnknownGroup,
    #[error("group already exists")]
    GroupExists,
    #[error("no welcome in message")]
    NotAWelcome,
    #[error("message is not an MLS protocol message")]
    NotProtocolMessage,
    #[error("unexpected MLS content: {0}")]
    UnexpectedContent(String),
    #[error("decryption failed (stale epoch, replay or wrong group)")]
    Decrypt,
    #[error("MLS credential does not match the delivery envelope's device")]
    SenderMismatch,
    #[error("MLS Welcome group does not match the expected chat")]
    GroupMismatch,
    #[error("MLS Welcome contains an unexpected device identity")]
    WelcomeRosterMismatch,
    #[error("direct MLS reset receipt conflict")]
    DirectResetConflict,
    #[error("attachment: {0}")]
    Attachment(String),
    // -- per-call E2EE media keys (see `call.rs`) --------------------------
    #[error("call key: group id must be 1..={max} bytes", max = call::MAX_GROUP_ID_LEN)]
    CallKeyInvalidGroupId,
    #[error("call key: call id must be 1..={max} bytes", max = call::MAX_CALL_ID_LEN)]
    CallKeyInvalidCallId,
    #[error("call key: group has no confirmed call peer yet")]
    CallKeyNoPeer,
    #[error("call key: device is no longer an active member of this epoch")]
    CallKeyInactiveGroup,
    #[error("call key: epoch mismatch: requested {envelope_epoch}, group is at {current_epoch}")]
    CallKeyEpochMismatch {
        envelope_epoch: u64,
        current_epoch: u64,
    },
    #[error("call key: already used for this call")]
    CallKeyAlreadyUsed,
    #[error("call key: envelope is malformed")]
    CallKeyEnvelopeMalformed,
    #[error("call key: envelope does not match this call, group, epoch or roster")]
    CallKeyEnvelopeMismatch,
    #[error("call key: envelope confirmation failed (peer derived a different key)")]
    CallKeyEnvelopeConfirmation,
    #[error("call key: derived key was already used for another call")]
    CallKeyReused,
}

/// Result of adding a member: the Commit must be broadcast to existing members,
/// the Welcome goes to the new device.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct AddMemberOutput {
    pub commit: Vec<u8>,
    pub welcome: Vec<u8>,
    pub epoch: u64,
}

/// What happened when an incoming MLS message was processed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Processed {
    Application(Vec<u8>),
    Proposal,
    Commit { epoch: u64 },
}

/// Group metadata safe to show in the UI.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct MemberInfo {
    pub leaf_index: u32,
    pub identity: Vec<u8>,
    pub signature_key: Vec<u8>,
}

/// One NEXUS device. Owns its MLS identity, key material and group states.
pub struct Client {
    provider: OpenMlsRustCrypto,
    signer: SignatureKeyPair,
    credential: CredentialWithKey,
    groups: HashMap<Vec<u8>, MlsGroup>,
    identity: Vec<u8>,
    persist: Option<storage::PersistentState>,
    snapshot: Option<storage::StateMap>,
    call_keys: call::CallKeyRegistry,
}

// Debug must never print key material or state contents.
impl std::fmt::Debug for Client {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Client")
            .field("identity", &String::from_utf8_lossy(&self.identity))
            .field("groups", &self.groups.len())
            .field("persistent", &self.persist.is_some())
            .finish()
    }
}

impl Client {
    /// Creates an in-memory device identity (tests, POC). State is lost on drop.
    pub fn new(identity: &[u8]) -> Result<Self, Error> {
        let (provider, signer, credential) = new_identity(identity)?;
        Ok(Self {
            provider,
            signer,
            credential,
            groups: HashMap::new(),
            identity: identity.to_vec(),
            persist: None,
            snapshot: None,
            call_keys: call::CallKeyRegistry::default(),
        })
    }

    /// Creates a persistent device: identity is generated and the initial state
    /// (including the signature key) is written to `path` under `key`.
    pub fn create(identity: &[u8], path: impl AsRef<Path>, key: &[u8]) -> Result<Self, Error> {
        let mut client = Self::new(identity)?;
        let state = storage::PersistentState::open(path, storage::MasterKey::from_bytes(key)?)?;
        client.write_meta()?;
        state.save(&client.storage_map())?;
        client.persist = Some(state);
        Ok(client)
    }

    /// Opens an existing persistent device. Fails on corruption, wrong key or a
    /// state file that belongs to another identity.
    pub fn open(identity: &[u8], path: impl AsRef<Path>, key: &[u8]) -> Result<Self, Error> {
        let state = storage::PersistentState::open(path, storage::MasterKey::from_bytes(key)?)?;
        let map = state.load()?;
        let meta = map
            .get(META_KEY)
            .ok_or_else(|| Error::Storage("state has no metadata".into()))?;
        let (stored_identity, public_key) = parse_meta(meta)?;
        if stored_identity != identity {
            return Err(Error::Storage(
                "state belongs to another device identity".into(),
            ));
        }

        let provider = OpenMlsRustCrypto::default();
        {
            let mut values = provider.storage().values.write().unwrap();
            *values = map;
        }
        let signer =
            SignatureKeyPair::read(provider.storage(), &public_key, SignatureScheme::ED25519)
                .ok_or_else(|| Error::Storage("signature key missing from state".into()))?;
        let credential = CredentialWithKey {
            credential: BasicCredential::new(identity.to_vec()).into(),
            signature_key: public_key.into(),
        };
        Ok(Self {
            provider,
            signer,
            credential,
            groups: HashMap::new(),
            identity: identity.to_vec(),
            persist: Some(state),
            snapshot: None,
            call_keys: call::CallKeyRegistry::default(),
        })
    }

    /// Rotates the storage key: re-encrypts the state and keeps the same data.
    pub fn rekey(&mut self, new_key: &[u8]) -> Result<(), Error> {
        match &mut self.persist {
            Some(state) => state.rekey(storage::MasterKey::from_bytes(new_key)?),
            None => Err(Error::Storage("in-memory client has no storage key".into())),
        }
    }

    pub fn is_persistent(&self) -> bool {
        self.persist.is_some()
    }

    /// Test hook: makes the next state commit fail (feature `test-faults`).
    #[cfg(feature = "test-faults")]
    pub fn inject_commit_failure(&self) -> Result<(), Error> {
        match &self.persist {
            Some(state) => {
                state.inject_commit_failure();
                Ok(())
            }
            None => Err(Error::Storage("in-memory client has no state file".into())),
        }
    }

    pub fn identity(&self) -> &[u8] {
        &self.identity
    }

    /// Public signature key of this device (safety number input).
    pub fn signature_key(&self) -> Vec<u8> {
        self.signer.to_public_vec()
    }

    /// Serialized KeyPackage to publish on the server for being added.
    ///
    /// The private part of the KeyPackage is written to storage as part of this
    /// call, so a later `open` can answer a Welcome. Without the commit the
    /// Welcome would fail with `NoMatchingKeyPackage`.
    pub fn key_package(&mut self) -> Result<Vec<u8>, Error> {
        self.transaction_global(|c| {
            let bundle = KeyPackage::builder()
                .build(CIPHERSUITE, &c.provider, &c.signer, c.credential.clone())
                .map_err(|e| Error::Mls(format!("{e:?}")))?;
            bundle
                .key_package()
                .tls_serialize_detached()
                .map_err(|e| Error::Mls(format!("{e:?}")))
        })
    }

    fn create_config() -> MlsGroupCreateConfig {
        MlsGroupCreateConfig::builder()
            .ciphersuite(CIPHERSUITE)
            .use_ratchet_tree_extension(true)
            .build()
    }

    fn join_config() -> MlsGroupJoinConfig {
        MlsGroupJoinConfig::builder()
            .use_ratchet_tree_extension(true)
            .build()
    }

    /// Device A creates a group for a NEXUS chat.
    pub fn create_group(&mut self, group_id: &[u8]) -> Result<u64, Error> {
        if self.groups.contains_key(group_id) || self.group_exists_in_storage(group_id)? {
            return Err(Error::GroupExists);
        }
        self.transaction(group_id, |c| {
            let group = MlsGroup::new_with_group_id(
                &c.provider,
                &c.signer,
                &Self::create_config(),
                GroupId::from_slice(group_id),
                c.credential.clone(),
            )
            .map_err(|e| Error::Mls(format!("{e:?}")))?;
            let epoch = group.epoch().as_u64();
            c.groups.insert(group_id.to_vec(), group);
            Ok(epoch)
        })
    }

    /// Adds a device using its KeyPackage. Commit is merged locally; the caller
    /// must deliver Commit to existing members and Welcome to the new one.
    pub fn add_member(
        &mut self,
        group_id: &[u8],
        key_package: &[u8],
    ) -> Result<AddMemberOutput, Error> {
        let kp_in = KeyPackageIn::tls_deserialize(&mut &key_package[..])
            .map_err(|e| Error::Mls(format!("key package: {e:?}")))?;
        let kp = kp_in
            .validate(self.provider.crypto(), ProtocolVersion::Mls10)
            .map_err(|e| Error::Mls(format!("key package validation: {e:?}")))?;

        self.transaction(group_id, |c| {
            let mut group = c.take_group(group_id)?;
            let result = (|| -> Result<AddMemberOutput, Error> {
                let (commit, welcome, _group_info) = group
                    .add_members(&c.provider, &c.signer, &[kp])
                    .map_err(|e| Error::Mls(format!("add_members: {e:?}")))?;
                group
                    .merge_pending_commit(&c.provider)
                    .map_err(|e| Error::Mls(format!("merge: {e:?}")))?;
                Ok(AddMemberOutput {
                    commit: commit
                        .tls_serialize_detached()
                        .map_err(|e| Error::Mls(format!("{e:?}")))?,
                    welcome: welcome
                        .tls_serialize_detached()
                        .map_err(|e| Error::Mls(format!("{e:?}")))?,
                    epoch: group.epoch().as_u64(),
                })
            })();
            c.put_group(group_id, group);
            result
        })
    }

    /// Joins a group from a Welcome message.
    pub fn join_group(&mut self, group_id: &[u8], welcome: &[u8]) -> Result<u64, Error> {
        self.join_group_internal(group_id, welcome, None)
    }

    /// Desktop strict join binds the embedded GroupId, authenticated Welcome
    /// signer, and every initial MLS leaf to the expected transport chat and
    /// its current allowed device roster. On mismatch the consumed KeyPackage
    /// is restored and no group is saved.
    pub fn join_group_checked(&mut self, group_id: &[u8], welcome: &[u8], expected_sender: &[u8], allowed_members: &[Vec<u8>]) -> Result<u64, Error> {
        if expected_sender.is_empty() || !allowed_members.iter().any(|d| d == expected_sender) || !allowed_members.contains(&self.identity) {
            return Err(Error::WelcomeRosterMismatch);
        }
        self.join_group_internal(group_id, welcome, Some((expected_sender, allowed_members)))
    }

    fn join_group_internal(&mut self, group_id: &[u8], welcome: &[u8], checked: Option<(&[u8], &[Vec<u8>])>) -> Result<u64, Error> {
        let message = MlsMessageIn::tls_deserialize(&mut &welcome[..])
            .map_err(|e| Error::Mls(format!("welcome: {e:?}")))?;
        let welcome = match message.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err(Error::NotAWelcome),
        };
        if checked.is_some() && self.persist.is_none() {
            self.snapshot = Some(self.storage_map());
        }
        self.transaction(group_id, |c| {
            let staged =
                StagedWelcome::new_from_welcome(&c.provider, &Self::join_config(), welcome, None)
                    .map_err(|e| Error::Mls(format!("staged welcome: {e:?}")))?;
            if let Some((sender, allowed)) = checked {
                if staged.group_context().group_id().as_slice() != group_id {
                    return Err(Error::GroupMismatch);
                }
                let author = staged.welcome_sender().map_err(|_| Error::SenderMismatch)?;
                if author.credential().serialized_content() != sender {
                    return Err(Error::SenderMismatch);
                }
                if staged.own_leaf_node().map(|leaf| leaf.credential().serialized_content()) != Some(c.identity.as_slice()) ||
                    staged.members().any(|m| !allowed.iter().any(|d| d.as_slice() == m.credential.serialized_content())) {
                    return Err(Error::WelcomeRosterMismatch);
                }
            }
            let group = staged
                .into_group(&c.provider)
                .map_err(|e| Error::Mls(format!("join: {e:?}")))?;
            let epoch = group.epoch().as_u64();
            c.groups.insert(group_id.to_vec(), group);
            Ok(epoch)
        })
    }

    /// Encrypts an application message for the current epoch. State is persisted
    /// before the ciphertext is returned: the caller may only send it afterwards.
    pub fn encrypt(&mut self, group_id: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, Error> {
        self.transaction(group_id, |c| {
            let mut group = c.take_group(group_id)?;
            let result = (|| -> Result<Vec<u8>, Error> {
                let out = group
                    .create_message(&c.provider, &c.signer, plaintext)
                    .map_err(|e| Error::Mls(format!("create_message: {e:?}")))?;
                out.tls_serialize_detached()
                    .map_err(|e| Error::Mls(format!("{e:?}")))
            })();
            c.put_group(group_id, group);
            result
        })
    }

    /// Processes any MLS message. Proposals are stored, commits are merged,
    /// application messages are returned as plaintext. State is persisted before
    /// returning: the caller may only acknowledge the server after `Ok`.
    pub fn process(&mut self, group_id: &[u8], message: &[u8]) -> Result<Processed, Error> {
        self.process_internal(group_id, message, None)
    }

    /// Desktop strict variant: authenticate the MLS sender credential against
    /// the device identity from a validated transport envelope before any
    /// decrypted content or mutated group state escapes this transaction.
    /// Existing client callers keep the original `process` API/FFI behavior.
    pub fn process_from(&mut self, group_id: &[u8], message: &[u8], expected_device: &[u8]) -> Result<Processed, Error> {
        if expected_device.is_empty() { return Err(Error::SenderMismatch); }
        self.process_internal(group_id, message, Some(expected_device))
    }

    fn process_internal(&mut self, group_id: &[u8], message: &[u8], expected_device: Option<&[u8]>) -> Result<Processed, Error> {
        let message_in = MlsMessageIn::tls_deserialize(&mut &message[..])
            .map_err(|_| Error::NotProtocolMessage)?;
        let protocol = message_in
            .try_into_protocol_message()
            .map_err(|_| Error::NotProtocolMessage)?;

        // The persistent desktop path is snapshotted by transaction(). Also
        // snapshot in-memory strict callers, to preserve their ratchet on a
        // mismatched authenticated sender.
        if expected_device.is_some() && self.persist.is_none() {
            self.snapshot = Some(self.storage_map());
        }
        self.transaction(group_id, |c| {
            let mut group = c.take_group(group_id)?;
            let result = (|| -> Result<Processed, Error> {
                let processed = group
                    .process_message(&c.provider, protocol)
                    .map_err(|_| Error::Decrypt)?;
                if let Some(expected) = expected_device {
                    if processed.credential().serialized_content() != expected {
                        return Err(Error::SenderMismatch);
                    }
                }
                match processed.into_content() {
                    ProcessedMessageContent::ApplicationMessage(app) => {
                        Ok(Processed::Application(app.into_bytes()))
                    }
                    ProcessedMessageContent::ProposalMessage(proposal) => {
                        group
                            .store_pending_proposal(c.provider.storage(), *proposal)
                            .map_err(|e| Error::Mls(format!("store proposal: {e:?}")))?;
                        Ok(Processed::Proposal)
                    }
                    ProcessedMessageContent::StagedCommitMessage(commit) => {
                        group
                            .merge_staged_commit(&c.provider, *commit)
                            .map_err(|e| Error::Mls(format!("merge commit: {e:?}")))?;
                        Ok(Processed::Commit {
                            epoch: group.epoch().as_u64(),
                        })
                    }
                    other => Err(Error::UnexpectedContent(format!("{other:?}"))),
                }
            })();
            c.put_group(group_id, group);
            result
        })
    }

    /// Removes a device by leaf index and merges the commit locally.
    pub fn remove_member(&mut self, group_id: &[u8], leaf_index: u32) -> Result<Vec<u8>, Error> {
        self.transaction(group_id, |c| {
            let mut group = c.take_group(group_id)?;
            let result = (|| -> Result<Vec<u8>, Error> {
                let (commit, _welcome, _gi) = group
                    .remove_members(&c.provider, &c.signer, &[LeafNodeIndex::new(leaf_index)])
                    .map_err(|e| Error::Mls(format!("remove_members: {e:?}")))?;
                group
                    .merge_pending_commit(&c.provider)
                    .map_err(|e| Error::Mls(format!("merge: {e:?}")))?;
                commit
                    .tls_serialize_detached()
                    .map_err(|e| Error::Mls(format!("{e:?}")))
            })();
            c.put_group(group_id, group);
            result
        })
    }

    /// Rotates this device's leaf keys (post-compromise security).
    pub fn self_update(&mut self, group_id: &[u8]) -> Result<Vec<u8>, Error> {
        self.transaction(group_id, |c| {
            let mut group = c.take_group(group_id)?;
            let result = (|| -> Result<Vec<u8>, Error> {
                let bundle = group
                    .self_update(&c.provider, &c.signer, LeafNodeParameters::default())
                    .map_err(|e| Error::Mls(format!("self_update: {e:?}")))?;
                group
                    .merge_pending_commit(&c.provider)
                    .map_err(|e| Error::Mls(format!("merge: {e:?}")))?;
                let (commit, _welcome, _gi) = bundle.into_contents();
                commit
                    .tls_serialize_detached()
                    .map_err(|e| Error::Mls(format!("{e:?}")))
            })();
            c.put_group(group_id, group);
            result
        })
    }

    pub fn epoch(&mut self, group_id: &[u8]) -> Result<u64, Error> {
        Ok(self.group_mut(group_id)?.epoch().as_u64())
    }

    pub fn members(&mut self, group_id: &[u8]) -> Result<Vec<MemberInfo>, Error> {
        let group = self.group_mut(group_id)?;
        Ok(group
            .members()
            .map(|m| MemberInfo {
                leaf_index: m.index.u32(),
                identity: m.credential.serialized_content().to_vec(),
                signature_key: m.signature_key.clone(),
            })
            .collect())
    }

    /// Safety number: stable hash over sorted member signature keys. Both sides
    /// must see the same group state (epoch) for the numbers to match.
    pub fn safety_number(&mut self, group_id: &[u8]) -> Result<String, Error> {
        let mut keys: Vec<Vec<u8>> = self
            .members(group_id)?
            .into_iter()
            .map(|m| m.signature_key)
            .collect();
        keys.sort();
        let mut hasher = sha2::Sha256::new();
        use sha2::Digest;
        for k in keys {
            hasher.update((k.len() as u32).to_be_bytes());
            hasher.update(k);
        }
        let digest = hasher.finalize();
        Ok(digest
            .chunks(5)
            .map(|c| {
                c.iter()
                    .fold(0u64, |acc, b| acc << 8 | *b as u64)
                    .to_string()
            })
            .collect::<Vec<_>>()
            .join(" "))
    }

    // -- storage / transaction internals -----------------------------------

    fn storage_map(&self) -> storage::StateMap {
        self.provider.storage().values.read().unwrap().clone()
    }

    fn restore_storage(&self, map: storage::StateMap) {
        let mut values = self.provider.storage().values.write().unwrap();
        *values = map;
    }

    fn write_meta(&mut self) -> Result<(), Error> {
        let meta = encode_meta(&self.identity, &self.signer.to_public_vec());
        self.provider
            .storage()
            .values
            .write()
            .unwrap()
            .insert(META_KEY.to_vec(), meta);
        Ok(())
    }

    fn group_exists_in_storage(&self, group_id: &[u8]) -> Result<bool, Error> {
        MlsGroup::load(self.provider.storage(), &GroupId::from_slice(group_id))
            .map(|g| g.is_some())
            .map_err(|e| Error::Storage(format!("load group: {e:?}")))
    }

    fn group_mut(&mut self, group_id: &[u8]) -> Result<&mut MlsGroup, Error> {
        if !self.groups.contains_key(group_id) {
            let loaded = MlsGroup::load(self.provider.storage(), &GroupId::from_slice(group_id))
                .map_err(|e| Error::Storage(format!("load group: {e:?}")))?;
            let group = loaded.ok_or(Error::UnknownGroup)?;
            self.groups.insert(group_id.to_vec(), group);
        }
        self.groups.get_mut(group_id).ok_or(Error::UnknownGroup)
    }

    /// Removes the group from the in-memory map (loading it first if needed) so
    /// the caller can borrow the provider independently.
    fn take_group(&mut self, group_id: &[u8]) -> Result<MlsGroup, Error> {
        if let Some(group) = self.groups.remove(group_id) {
            return Ok(group);
        }
        MlsGroup::load(self.provider.storage(), &GroupId::from_slice(group_id))
            .map_err(|e| Error::Storage(format!("load group: {e:?}")))?
            .ok_or(Error::UnknownGroup)
    }

    fn put_group(&mut self, group_id: &[u8], group: MlsGroup) {
        self.groups.insert(group_id.to_vec(), group);
    }

    fn transaction<T>(
        &mut self,
        group_id: &[u8],
        f: impl FnOnce(&mut Self) -> Result<T, Error>,
    ) -> Result<T, Error> {
        let existed = self.groups.contains_key(group_id);
        if self.persist.is_some() {
            self.snapshot = Some(self.storage_map());
        }
        match f(self) {
            Ok(value) => match self.persist_state() {
                Ok(()) => Ok(value),
                Err(e) => {
                    self.rollback(group_id, existed);
                    Err(e)
                }
            },
            Err(e) => {
                self.rollback(group_id, existed);
                Err(e)
            }
        }
    }

    /// Transaction for operations without a group id (KeyPackage generation).
    fn transaction_global<T>(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<T, Error>,
    ) -> Result<T, Error> {
        if self.persist.is_some() {
            self.snapshot = Some(self.storage_map());
        }
        match f(self) {
            Ok(value) => match self.persist_state() {
                Ok(()) => Ok(value),
                Err(e) => {
                    self.restore_snapshot_only();
                    Err(e)
                }
            },
            Err(e) => {
                self.restore_snapshot_only();
                Err(e)
            }
        }
    }

    fn restore_snapshot_only(&mut self) {
        if let Some(snapshot) = self.snapshot.take() {
            self.restore_storage(snapshot);
        }
    }

    fn persist_state(&mut self) -> Result<(), Error> {
        if let Some(state) = &self.persist {
            state.save(&self.storage_map())?;
        }
        self.snapshot = None;
        Ok(())
    }

    fn rollback(&mut self, group_id: &[u8], existed: bool) {
        let Some(snapshot) = self.snapshot.take() else {
            return;
        };
        self.restore_storage(snapshot);
        if existed {
            match MlsGroup::load(self.provider.storage(), &GroupId::from_slice(group_id)) {
                Ok(Some(group)) => {
                    self.groups.insert(group_id.to_vec(), group);
                }
                _ => {
                    self.groups.remove(group_id);
                }
            }
        } else {
            self.groups.remove(group_id);
        }
    }
}

fn new_identity(
    identity: &[u8],
) -> Result<(OpenMlsRustCrypto, SignatureKeyPair, CredentialWithKey), Error> {
    let provider = OpenMlsRustCrypto::default();
    let signer = SignatureKeyPair::new(SignatureScheme::ED25519)
        .map_err(|e| Error::Mls(format!("{e:?}")))?;
    signer
        .store(provider.storage())
        .map_err(|e| Error::Mls(format!("{e:?}")))?;
    let credential = CredentialWithKey {
        credential: BasicCredential::new(identity.to_vec()).into(),
        signature_key: signer.to_public_vec().into(),
    };
    Ok((provider, signer, credential))
}

fn encode_meta(identity: &[u8], public_key: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(1 + 8 + identity.len() + public_key.len());
    out.push(META_VERSION);
    out.extend_from_slice(&(identity.len() as u32).to_be_bytes());
    out.extend_from_slice(identity);
    out.extend_from_slice(&(public_key.len() as u32).to_be_bytes());
    out.extend_from_slice(public_key);
    out
}

fn parse_meta(bytes: &[u8]) -> Result<(Vec<u8>, Vec<u8>), Error> {
    if bytes.len() < 9 || bytes[0] != META_VERSION {
        return Err(Error::Storage("unsupported state metadata".into()));
    }
    let mut pos = 1usize;
    let read = |pos: &mut usize| -> Result<Vec<u8>, Error> {
        if *pos + 4 > bytes.len() {
            return Err(Error::Storage("truncated metadata".into()));
        }
        let len = u32::from_be_bytes([
            bytes[*pos],
            bytes[*pos + 1],
            bytes[*pos + 2],
            bytes[*pos + 3],
        ]) as usize;
        *pos += 4;
        if *pos + len > bytes.len() {
            return Err(Error::Storage("truncated metadata".into()));
        }
        let v = bytes[*pos..*pos + len].to_vec();
        *pos += len;
        Ok(v)
    };
    let identity = read(&mut pos)?;
    let public_key = read(&mut pos)?;
    Ok((identity, public_key))
}
