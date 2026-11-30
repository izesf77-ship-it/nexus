//! NEXUS MLS crypto core (POC B).
//!
//! High-level, mobile-friendly wrapper around OpenMLS 0.9.x. The public API
//! never returns private key material: callers only see serialized KeyPackages,
//! Welcome/Commit/Application messages and group metadata.
//!
//! Design constraints (see docs/stage2/POC_CRYPTO_CORE.md):
//! - the server is not a group member and never sees plaintext;
//! - each device is an MLS leaf, so multi-device is group membership;
//! - a newly added device does not receive history automatically.

use std::collections::HashMap;

use openmls::prelude::tls_codec::{Deserialize, Serialize};
use openmls::prelude::*;
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;
use openmls_traits::types::SignatureScheme;
use thiserror::Error;

pub mod attachment;
pub mod ffi;

pub const CIPHERSUITE: Ciphersuite = Ciphersuite::MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519;

#[derive(Debug, Error)]
pub enum Error {
    #[error("mls: {0}")]
    Mls(String),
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
    #[error("attachment: {0}")]
    Attachment(String),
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
}

impl Client {
    /// Creates a device identity. `identity` is an opaque device id (never a
    /// phone number); it is embedded in the MLS credential.
    pub fn new(identity: &[u8]) -> Result<Self, Error> {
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
        Ok(Self {
            provider,
            signer,
            credential,
            groups: HashMap::new(),
            identity: identity.to_vec(),
        })
    }

    pub fn identity(&self) -> &[u8] {
        &self.identity
    }

    /// Public signature key of this device (safe number input).
    pub fn signature_key(&self) -> Vec<u8> {
        self.signer.to_public_vec()
    }

    /// Serialized KeyPackage to publish on the server for being added.
    pub fn key_package(&self) -> Result<Vec<u8>, Error> {
        let bundle = KeyPackage::builder()
            .build(
                CIPHERSUITE,
                &self.provider,
                &self.signer,
                self.credential.clone(),
            )
            .map_err(|e| Error::Mls(format!("{e:?}")))?;
        bundle
            .key_package()
            .tls_serialize_detached()
            .map_err(|e| Error::Mls(format!("{e:?}")))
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
        if self.groups.contains_key(group_id) {
            return Err(Error::GroupExists);
        }
        let group = MlsGroup::new_with_group_id(
            &self.provider,
            &self.signer,
            &Self::create_config(),
            GroupId::from_slice(group_id),
            self.credential.clone(),
        )
        .map_err(|e| Error::Mls(format!("{e:?}")))?;
        let epoch = group.epoch().as_u64();
        self.groups.insert(group_id.to_vec(), group);
        Ok(epoch)
    }

    /// Adds a device using its KeyPackage. The commit is merged locally; the
    /// caller must deliver Commit to existing members and Welcome to the new one.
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

        let group = self.groups.get_mut(group_id).ok_or(Error::UnknownGroup)?;
        let (commit, welcome, _group_info) = group
            .add_members(&self.provider, &self.signer, &[kp])
            .map_err(|e| Error::Mls(format!("add_members: {e:?}")))?;
        group
            .merge_pending_commit(&self.provider)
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
    }

    /// Joins a group from a Welcome message.
    pub fn join_group(&mut self, group_id: &[u8], welcome: &[u8]) -> Result<u64, Error> {
        let message = MlsMessageIn::tls_deserialize(&mut &welcome[..])
            .map_err(|e| Error::Mls(format!("welcome: {e:?}")))?;
        let welcome = match message.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err(Error::NotAWelcome),
        };
        let staged = StagedWelcome::new_from_welcome(
            &self.provider,
            &Self::join_config(),
            welcome,
            None,
        )
        .map_err(|e| Error::Mls(format!("staged welcome: {e:?}")))?;
        let group = staged
            .into_group(&self.provider)
            .map_err(|e| Error::Mls(format!("join: {e:?}")))?;
        let epoch = group.epoch().as_u64();
        self.groups.insert(group_id.to_vec(), group);
        Ok(epoch)
    }

    /// Encrypts an application message for the current epoch.
    pub fn encrypt(&mut self, group_id: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, Error> {
        let group = self.groups.get_mut(group_id).ok_or(Error::UnknownGroup)?;
        let out = group
            .create_message(&self.provider, &self.signer, plaintext)
            .map_err(|e| Error::Mls(format!("create_message: {e:?}")))?;
        out.tls_serialize_detached()
            .map_err(|e| Error::Mls(format!("{e:?}")))
    }

    /// Processes any MLS message. Proposals are stored, commits are merged,
    /// application messages are returned as plaintext.
    pub fn process(&mut self, group_id: &[u8], message: &[u8]) -> Result<Processed, Error> {
        let message_in = MlsMessageIn::tls_deserialize(&mut &message[..])
            .map_err(|_| Error::NotProtocolMessage)?;
        let protocol = message_in
            .try_into_protocol_message()
            .map_err(|_| Error::NotProtocolMessage)?;

        let group = self.groups.get_mut(group_id).ok_or(Error::UnknownGroup)?;
        let processed = group
            .process_message(&self.provider, protocol)
            .map_err(|_| Error::Decrypt)?;

        match processed.into_content() {
            ProcessedMessageContent::ApplicationMessage(app) => {
                Ok(Processed::Application(app.into_bytes()))
            }
            ProcessedMessageContent::ProposalMessage(proposal) => {
                group
                    .store_pending_proposal(self.provider.storage(), *proposal)
                    .map_err(|e| Error::Mls(format!("store proposal: {e:?}")))?;
                Ok(Processed::Proposal)
            }
            ProcessedMessageContent::StagedCommitMessage(commit) => {
                group
                    .merge_staged_commit(&self.provider, *commit)
                    .map_err(|e| Error::Mls(format!("merge commit: {e:?}")))?;
                Ok(Processed::Commit {
                    epoch: group.epoch().as_u64(),
                })
            }
            other => Err(Error::UnexpectedContent(format!("{other:?}"))),
        }
    }

    /// Removes a device by leaf index and merges the commit locally.
    pub fn remove_member(&mut self, group_id: &[u8], leaf_index: u32) -> Result<Vec<u8>, Error> {
        let group = self.groups.get_mut(group_id).ok_or(Error::UnknownGroup)?;
        let (commit, _welcome, _gi) = group
            .remove_members(
                &self.provider,
                &self.signer,
                &[LeafNodeIndex::new(leaf_index)],
            )
            .map_err(|e| Error::Mls(format!("remove_members: {e:?}")))?;
        group
            .merge_pending_commit(&self.provider)
            .map_err(|e| Error::Mls(format!("merge: {e:?}")))?;
        commit
            .tls_serialize_detached()
            .map_err(|e| Error::Mls(format!("{e:?}")))
    }

    /// Rotates this device's leaf keys (post-compromise security).
    pub fn self_update(&mut self, group_id: &[u8]) -> Result<Vec<u8>, Error> {
        let group = self.groups.get_mut(group_id).ok_or(Error::UnknownGroup)?;
        let bundle = group
            .self_update(
                &self.provider,
                &self.signer,
                LeafNodeParameters::default(),
            )
            .map_err(|e| Error::Mls(format!("self_update: {e:?}")))?;
        group
            .merge_pending_commit(&self.provider)
            .map_err(|e| Error::Mls(format!("merge: {e:?}")))?;
        let (commit, _welcome, _gi) = bundle.into_contents();
        commit
            .tls_serialize_detached()
            .map_err(|e| Error::Mls(format!("{e:?}")))
    }

    pub fn epoch(&self, group_id: &[u8]) -> Result<u64, Error> {
        let group = self.groups.get(group_id).ok_or(Error::UnknownGroup)?;
        Ok(group.epoch().as_u64())
    }

    pub fn members(&self, group_id: &[u8]) -> Result<Vec<MemberInfo>, Error> {
        let group = self.groups.get(group_id).ok_or(Error::UnknownGroup)?;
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
    pub fn safety_number(&self, group_id: &[u8]) -> Result<String, Error> {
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
}
