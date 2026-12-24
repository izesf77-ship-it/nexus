//! Desktop-only durable control metadata for the one-command MLS sidecar.
//!
//! The mobile NXEK wire/key derivation remains unchanged. This wrapper adds a
//! local authorization journal to the existing encrypted NXMS state map, under
//! the same exclusive lock and atomic commit. It never writes media key bytes,
//! envelopes or service tokens; SHA-256 fingerprints of high-entropy derived
//! keys detect accidental reuse. The server still decides whether a call is
//! active; this journal is an additional local fence, not server authorization.
use crate::{call::CallKey, Client, Error};
use openmls_traits::OpenMlsProvider;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::time::{SystemTime, UNIX_EPOCH};
use zeroize::Zeroizing;

const JOURNAL_KEY: &[u8] = b"nexus.desktop.call-registry.v1";
const VERSION: u8 = 1;
const MAX_RECORDS: usize = 1024;
const MAX_EPOCHS: usize = 32;
const MAX_BYTES: usize = 8 * 1024 * 1024;
/// Desktop policy limit: a call cannot outlive this time from its server ULID.
/// This is intentionally conservative and must not be confused with the
/// server's ringing timeout or a LiveKit token expiry.
pub const DESKTOP_CALL_MAX_AGE_MS: u64 = 24 * 60 * 60 * 1000;
const FUTURE_SKEW_MS: u64 = 5 * 60 * 1000;
const ULID_ALPHABET: &[u8] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

fn storage_error() -> Error { Error::Storage("desktop call registry invalid or unavailable".into()) }
fn id_time(id: &[u8]) -> Result<u64, Error> {
    if id.len() != 26 || !id.iter().all(|b| ULID_ALPHABET.contains(b)) || id[0] > b'7' {
        return Err(Error::CallKeyInvalidCallId);
    }
    let mut time = 0u64;
    for b in &id[..10] {
        let digit = ULID_ALPHABET.iter().position(|v| v == b).ok_or(Error::CallKeyInvalidCallId)?;
        time = (time << 5) | digit as u64;
    }
    Ok(time)
}
fn canonical_id(id: &[u8]) -> Result<String, Error> {
    id_time(id)?;
    Ok(String::from_utf8(id.to_vec()).map_err(|_| Error::CallKeyInvalidCallId)?)
}
fn lease_id(lease: &str) -> Result<(), Error> {
    if lease.len() != 32 || !lease.as_bytes().iter().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b)) {
        return Err(Error::CallKeyEnvelopeMismatch);
    }
    Ok(())
}
fn system_ms() -> Result<u64, Error> {
    let duration = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|_| storage_error())?;
    u64::try_from(duration.as_millis()).map_err(|_| storage_error())
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct KeyStamp {
    epoch: u64,
    fingerprint: [u8; 32],
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    // None only for a terminal event received before key setup.
    group: Option<String>,
    lease: Option<String>,
    stamps: Vec<KeyStamp>,
    retired: bool,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Journal {
    version: u8,
    /// Irreversible observed local time prevents clock rollback from reviving
    /// IDs whose tombstones were pruned after their fixed maximum lifetime.
    high_water_ms: u64,
    /// When a retire intent cannot be stored without evicting an unexpired
    /// record, conservatively deny all derivation until it too must be expired.
    deny_until_ms: u64,
    entries: BTreeMap<String, Entry>,
}
impl Default for Journal {
    fn default() -> Self {
        Self { version: VERSION, high_water_ms: 0, deny_until_ms: 0, entries: BTreeMap::new() }
    }
}
impl Journal {
    fn decode(bytes: &[u8]) -> Result<Self, Error> {
        if bytes.len() > MAX_BYTES { return Err(storage_error()); }
        let journal: Self = serde_json::from_slice(bytes).map_err(|_| storage_error())?;
        if journal.version != VERSION || journal.entries.len() > MAX_RECORDS || journal.high_water_ms > (1u64<<48) ||
            journal.deny_until_ms > journal.high_water_ms.saturating_add(DESKTOP_CALL_MAX_AGE_MS + FUTURE_SKEW_MS) {
            return Err(storage_error());
        }
        let mut seen = HashSet::new();
        for (call, entry) in &journal.entries {
            id_time(call.as_bytes()).map_err(|_| storage_error())?;
            match (&entry.group, &entry.lease) {
                (Some(group), Some(lease)) => {
                    id_time(group.as_bytes()).map_err(|_| storage_error())?;
                    lease_id(lease).map_err(|_| storage_error())?;
                    if entry.stamps.is_empty() { return Err(storage_error()); }
                }
                (None,None) if entry.retired && entry.stamps.is_empty() => {},
                _ => return Err(storage_error()),
            }
            if entry.stamps.len() > MAX_EPOCHS || entry.stamps.windows(2).any(|s| s[0].epoch >= s[1].epoch) { return Err(storage_error()); }
            for stamp in &entry.stamps {
                if !seen.insert(stamp.fingerprint) { return Err(storage_error()); }
            }
        }
        Ok(journal)
    }
    fn observe(&mut self, now: u64) -> Result<(), Error> {
        if now > (1u64<<48) { return Err(storage_error()); }
        self.high_water_ms = self.high_water_ms.max(now);
        // All keys from these IDs are already forbidden by authorize_id().
        let high_water = self.high_water_ms;
        self.entries.retain(|call, _| {
            id_time(call.as_bytes()).map(|created| created.saturating_add(DESKTOP_CALL_MAX_AGE_MS) > high_water).unwrap_or(true)
        });
        if self.deny_until_ms <= high_water { self.deny_until_ms = 0; }
        Ok(())
    }
    fn authorize_id(&self, call: &str) -> Result<(), Error> {
        let created = id_time(call.as_bytes())?;
        if created > self.high_water_ms.saturating_add(FUTURE_SKEW_MS) ||
            created.saturating_add(DESKTOP_CALL_MAX_AGE_MS) <= self.high_water_ms {
            return Err(Error::CallKeyAlreadyUsed);
        }
        Ok(())
    }
    fn authorize(&self, call: &str, group: &str, lease: &str, expected: Option<u64>) -> Result<(), Error> {
        self.authorize_id(call)?;
        lease_id(lease)?;
        if self.deny_until_ms > self.high_water_ms { return Err(Error::CallKeyAlreadyUsed); }
        if let Some(entry) = self.entries.get(call) {
            if entry.retired || entry.group.as_deref() != Some(group) || entry.lease.as_deref() != Some(lease) {
                return Err(Error::CallKeyAlreadyUsed);
            }
            if let (Some(expected),Some(last)) = (expected,entry.stamps.last()) {
                if expected < last.epoch { return Err(Error::CallKeyAlreadyUsed); }
            }
        } else if self.entries.len() >= MAX_RECORDS {
            return Err(storage_error());
        }
        Ok(())
    }
    fn record(&mut self, call: &str, group: &str, lease: &str, key: &CallKey) -> Result<(), Error> {
        self.record_stamp(call, group, lease, key.epoch(), Sha256::digest(key.key_bytes()).into())
    }
    fn record_stamp(&mut self, call: &str, group: &str, lease: &str, epoch: u64, fp: [u8;32]) -> Result<(), Error> {
        self.authorize(call,group,lease,Some(epoch))?;
        for (other,entry) in &self.entries {
            for stamp in &entry.stamps {
                if stamp.fingerprint == fp && (other != call || stamp.epoch != epoch) { return Err(Error::CallKeyReused); }
            }
        }
        let entry = self.entries.entry(call.to_string()).or_insert_with(|| Entry {
            group:Some(group.to_string()), lease:Some(lease.to_string()), stamps:Vec::new(), retired:false,
        });
        if let Some(last) = entry.stamps.last() {
            if epoch == last.epoch {
                if fp != last.fingerprint { return Err(Error::CallKeyEnvelopeMismatch); }
                return Ok(());
            }
            if epoch < last.epoch { return Err(Error::CallKeyAlreadyUsed); }
        }
        if entry.stamps.len() >= MAX_EPOCHS {
            // Refuse rather than evict an old fingerprint and allow a reuse.
            entry.retired = true;
            return Err(Error::CallKeyAlreadyUsed);
        }
        entry.stamps.push(KeyStamp{epoch,fingerprint:fp});
        Ok(())
    }
    fn check(&self, call: &str, group: &str, lease: &str, epoch: u64) -> Result<(), Error> {
        self.authorize(call,group,lease,Some(epoch))?;
        if self.entries.get(call).and_then(|e|e.stamps.last()).map(|s|s.epoch) != Some(epoch) {
            return Err(Error::CallKeyAlreadyUsed);
        }
        Ok(())
    }
    fn retire(&mut self, call: &str) -> Result<(), Error> {
        let created = id_time(call.as_bytes())?;
        if created.saturating_add(DESKTOP_CALL_MAX_AGE_MS) <= self.high_water_ms { return Ok(()); }
        self.authorize_id(call)?;
        if let Some(entry) = self.entries.get_mut(call) { entry.retired = true; return Ok(()); }
        if self.entries.len() >= MAX_RECORDS {
            // Do not discard other unexpired tombstones. A global, persisted
            // deny fence guarantees this untracked retirement cannot be reused.
            self.deny_until_ms = self.deny_until_ms.max(created.saturating_add(DESKTOP_CALL_MAX_AGE_MS));
            return Ok(());
        }
        self.entries.insert(call.to_string(), Entry { group:None, lease:None, stamps:Vec::new(), retired:true });
        Ok(())
    }
}
impl Client {
    fn load_desktop_call_journal(&self, now: u64) -> Result<Journal, Error> {
        if !self.is_persistent() { return Err(storage_error()); }
        let values = self.provider.storage().values.read().map_err(|_| storage_error())?;
        let mut journal = match values.get(JOURNAL_KEY) {
            Some(data) => Journal::decode(data)?,
            None => Journal::default(),
        };
        journal.observe(now)?;
        Ok(journal)
    }
    fn persist_desktop_call_journal(&mut self, journal: &Journal) -> Result<(), Error> {
        let bytes = serde_json::to_vec(journal).map_err(|_| storage_error())?;
        if bytes.len() > MAX_BYTES { return Err(storage_error()); }
        // This is the same NXMS atomic-write transaction and lock as the MLS
        // provider map. A persist failure cannot return derived key material.
        self.transaction_global(|c| {
            c.provider.storage().values.write().map_err(|_| storage_error())?.insert(JOURNAL_KEY.to_vec(), bytes);
            Ok(())
        })
    }

    /// The local process/session lease is random metadata kept only by the
    /// trusted host, NOT a media key. Reusing the call ID after host restart
    /// with a different lease is forbidden. Native subprocesses may safely
    /// continue with the same host lease.
    pub fn desktop_call_key_export(&mut self, group: &[u8], call: &[u8], lease: &str, expected_epoch: Option<u64>) -> Result<CallKey, Error> {
        let gid = canonical_id(group)?;
        let cid = canonical_id(call)?;
        let mut journal = self.load_desktop_call_journal(system_ms()?)?;
        let result = (|| {
            journal.authorize(&cid,&gid,lease,expected_epoch)?;
            let key = self.export_call_key(group,call,expected_epoch)?;
            journal.record(&cid,&gid,lease,&key)?;
            Ok(key)
        })();
        // Keep a new high-water mark even after a deny, so clock rollback
        // cannot revive a just-observed expired call.
        self.persist_desktop_call_journal(&journal)?;
        result
    }
    pub fn desktop_call_key_envelope(&mut self, group: &[u8], call: &[u8], lease: &str, expected_epoch: Option<u64>) -> Result<Vec<u8>, Error> {
        let gid = canonical_id(group)?;
        let cid = canonical_id(call)?;
        let mut journal = self.load_desktop_call_journal(system_ms()?)?;
        let result = (|| {
            journal.authorize(&cid,&gid,lease,expected_epoch)?;
            let key = self.export_call_key(group,call,expected_epoch)?;
            journal.record(&cid,&gid,lease,&key)?;
            self.call_key_envelope(group,call,Some(key.epoch())).map(Zeroizing::new)
        })();
        self.persist_desktop_call_journal(&journal)?;
        result.map(|bytes| bytes.to_vec())
    }
    pub fn desktop_call_key_accept(&mut self, group: &[u8], call: &[u8], lease: &str, envelope: &[u8]) -> Result<CallKey, Error> {
        let gid = canonical_id(group)?;
        let cid = canonical_id(call)?;
        let mut journal = self.load_desktop_call_journal(system_ms()?)?;
        let result = (|| {
            journal.authorize(&cid,&gid,lease,None)?;
            let key = self.accept_call_key_envelope(group,call,envelope)?;
            journal.record(&cid,&gid,lease,&key)?;
            Ok(key)
        })();
        self.persist_desktop_call_journal(&journal)?;
        result
    }
    pub fn desktop_call_key_check(&mut self, group: &[u8], call: &[u8], lease: &str, epoch: u64) -> Result<(), Error> {
        let gid = canonical_id(group)?;
        let cid = canonical_id(call)?;
        let mut journal = self.load_desktop_call_journal(system_ms()?)?;
        let result = (|| {
            journal.check(&cid,&gid,lease,epoch)?;
            // Re-derive locally at the exact epoch and compare the durable
            // fingerprint too. This rejects a replacement/forked MLS group
            // even if its numerical epoch happens to be the same.
            let key = self.export_call_key(group,call,Some(epoch))?;
            journal.record(&cid,&gid,lease,&key)
        })();
        self.persist_desktop_call_journal(&journal)?;
        result
    }
    pub fn desktop_call_key_retire(&mut self, call: &[u8]) -> Result<(), Error> {
        let cid = canonical_id(call)?;
        let mut journal = self.load_desktop_call_journal(system_ms()?)?;
        let result = journal.retire(&cid);
        self.persist_desktop_call_journal(&journal)?;
        result?;
        self.retire_call_key(call)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const LEASE: &str = "0123456789abcdef0123456789abcdef";
    const OTHER_LEASE: &str = "fedcba9876543210fedcba9876543210";
    const NOW: u64 = 1_800_000_000_000;
    fn id(ms:u64, tail:u8)->String {
        let mut bytes=[b'0';26];
        let mut value=ms;
        for i in (0..10).rev(){bytes[i]=ULID_ALPHABET[(value&31)as usize];value>>=5;}
        bytes[25]=tail;String::from_utf8(bytes.to_vec()).unwrap()
    }
    fn roundtrip(j:&Journal)->Journal { Journal::decode(&serde_json::to_vec(j).unwrap()).unwrap() }
    #[test]
    fn same_lease_and_epoch_idempotent_but_cross_lease_group_epoch_or_fingerprint_reuse_denied() {
        let mut j=Journal::default();j.observe(NOW).unwrap();
        let c=id(NOW,b'1');let g=id(NOW,b'2');let g2=id(NOW,b'3');let c2=id(NOW,b'4');
        j.record_stamp(&c,&g,LEASE,1,[1;32]).unwrap();
        j=roundtrip(&j);
        assert!(j.record_stamp(&c,&g,LEASE,1,[1;32]).is_ok());
        assert!(j.record_stamp(&c,&g,LEASE,1,[2;32]).is_err());
        assert!(j.authorize(&c,&g,OTHER_LEASE,None).is_err());
        assert!(j.authorize(&c,&g2,LEASE,None).is_err());
        assert!(j.record_stamp(&c2,&g,LEASE,1,[1;32]).is_err());
        j.record_stamp(&c,&g,LEASE,2,[2;32]).unwrap();
        j=roundtrip(&j);assert!(j.authorize(&c,&g,LEASE,Some(1)).is_err());
        assert!(j.check(&c,&g,LEASE,1).is_err());assert!(j.check(&c,&g,LEASE,2).is_ok());
    }
    #[test]
    fn retirement_before_or_after_setup_survives_serialization_and_expiry_cannot_be_rolled_back() {
        let mut j=Journal::default();j.observe(NOW).unwrap();
        let c=id(NOW,b'1');let c2=id(NOW,b'2');let g=id(NOW,b'3');
        j.retire(&c).unwrap();j.record_stamp(&c2,&g,LEASE,1,[1;32]).unwrap();j.retire(&c2).unwrap();
        j=roundtrip(&j);
        assert!(j.authorize(&c,&g,LEASE,None).is_err());assert!(j.authorize(&c2,&g,LEASE,None).is_err());
        j.observe(NOW+DESKTOP_CALL_MAX_AGE_MS).unwrap();assert!(j.entries.is_empty());
        j=roundtrip(&j);j.observe(NOW).unwrap();
        assert!(j.authorize(&c,&g,LEASE,None).is_err());assert!(j.authorize(&c2,&g,LEASE,None).is_err());
        let fresh=id(NOW+DESKTOP_CALL_MAX_AGE_MS,b'4');assert!(j.authorize(&fresh,&g,LEASE,None).is_ok());
    }
    #[test]
    fn capacity_retirement_sets_global_fence_without_evicting_unexpired_tombstones() {
        let mut j=Journal::default();j.observe(NOW).unwrap();
        for n in 0..MAX_RECORDS {
            let time=NOW-(n as u64);let c=id(time,b'1');j.retire(&c).unwrap();
        }
        let overflow=id(NOW,b'2');j.retire(&overflow).unwrap();assert_eq!(j.entries.len(),MAX_RECORDS);
        j=roundtrip(&j);assert!(j.authorize(&overflow,&id(NOW,b'3'),LEASE,None).is_err());
        j.observe(NOW-1).unwrap();assert!(j.authorize(&overflow,&id(NOW,b'3'),LEASE,None).is_err());
        j.observe(NOW+DESKTOP_CALL_MAX_AGE_MS).unwrap();assert_eq!(j.deny_until_ms,0);assert!(j.authorize(&overflow,&id(NOW,b'3'),LEASE,None).is_err());
    }
    #[test]
    fn corrupt_state_and_invalid_lease_or_future_id_are_rejected() {
        assert!(Journal::decode(b"{\"version\":2}").is_err());
        let mut j=Journal::default();j.observe(NOW).unwrap();
        assert!(j.authorize(&id(NOW,b'1'),&id(NOW,b'2'),"not-a-lease",None).is_err());
        assert!(j.authorize(&id(NOW+FUTURE_SKEW_MS+1,b'1'),&id(NOW,b'2'),LEASE,None).is_err());
        assert!(id_time(b"INVALID").is_err());
    }
}
