//! Strict incoming direct-chat replacement with a persistent native receipt.
//! The enclosing OpenMLS transaction persists both the replacement and receipt
//! in the SAME encrypted state file. No externally supplied digest is trusted.
use super::{Client, Error};
use openmls::prelude::tls_codec::Deserialize;
use openmls::prelude::*;
use sha2::{Digest,Sha256};
use zeroize::Zeroizing;
use serde::{Deserialize as SerdeDeserialize, Serialize as SerdeSerialize};

const RECEIPT_PREFIX: &[u8] = b"nexus.direct-rekey.v1|";
const DIGEST_DOMAIN: &[u8] = b"nexus.direct-rekey.receipt.v1";
const BIND_LABEL: &str = "nexus-direct-rekey-state-binding-v1";

#[derive(Clone, Debug, PartialEq, Eq, SerdeDeserialize, SerdeSerialize)]
struct DirectResetReceipt {
    seq: u64,
    event: Vec<u8>,
    sender: Vec<u8>,
    digest: [u8;32],
    epoch: u64,
    // Hash of a domain-separated MLS exporter, never sent to callers.
    binding: [u8;32],
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DirectResetResult {
    pub seq: u64,
    pub event: Vec<u8>,
    pub sender: Vec<u8>,
    pub digest: [u8;32],
    pub epoch: u64,
    pub duplicate: bool,
}

impl DirectResetReceipt {
    fn result(&self,duplicate:bool)->DirectResetResult{
        DirectResetResult{seq:self.seq,event:self.event.clone(),sender:self.sender.clone(),digest:self.digest,epoch:self.epoch,duplicate}
    }
}

fn ulid(s:&[u8])->bool {
    s.len()==26 && (b'0'..=b'7').contains(&s[0]) &&
        s.iter().all(|c| b"0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains(c))
}
fn receipt_key(group_id:&[u8])->Vec<u8>{
    let mut k=RECEIPT_PREFIX.to_vec();k.extend_from_slice(group_id);k
}
fn digest(group_id:&[u8],seq:u64,event:&[u8],sender:&[u8],welcome:&[u8],commit:&[u8])->[u8;32]{
    let mut h=Sha256::new();h.update(DIGEST_DOMAIN);h.update(seq.to_be_bytes());
    for bytes in [group_id,event,sender,welcome,commit] {
        h.update((bytes.len() as u32).to_be_bytes());h.update(bytes);
    }
    h.finalize().into()
}
fn state_binding(c:&Client,group:&MlsGroup,digest:&[u8;32])->Result<[u8;32],Error>{
    let secret=Zeroizing::new(group.export_secret(c.provider.crypto(),BIND_LABEL,digest,32)
        .map_err(|_|Error::DirectResetConflict)?);
    Ok(Sha256::digest(secret.as_slice()).into())
}
impl Client {
    /// Only for a DIRECT chat's authenticated peer reset, after current server
    /// membership has independently proved the two devices belong to the two
    /// distinct participants. A group can contain exactly those two leaves.
    /// No outgoing reset or generic roster mutation is authorized here.
    pub fn replace_direct_group_checked(
        &mut self,group_id:&[u8],seq:u64,event:&[u8],sender:&[u8],welcome:&[u8],commit:&[u8]
    )->Result<DirectResetResult,Error>{
        if self.persist.is_none()||seq==0||seq>9_007_199_254_740_991||
            !ulid(group_id)||!ulid(event)||!ulid(sender)||!ulid(&self.identity)||
            sender==self.identity.as_slice()||welcome.is_empty()||welcome.len()>1024*1024||
            commit.is_empty()||commit.len()>1024*1024 {
            return Err(Error::DirectResetConflict);
        }
        let hash=digest(group_id,seq,event,sender,welcome,commit);
        let key=receipt_key(group_id);
        let existing={
            let values=self.provider.storage().values.read().unwrap();
            values.get(&key).map(|raw|{
                serde_json::from_slice::<DirectResetReceipt>(raw)
                    .map_err(|_|Error::DirectResetConflict)
            }).transpose()?
        };
        if let Some(old)=existing {
            if seq<old.seq || (seq!=old.seq && old.event==event) {return Err(Error::DirectResetConflict);}
            if seq==old.seq {
                if old.event!=event||old.sender!=sender||old.digest!=hash{return Err(Error::DirectResetConflict);}
                // A receipt isn't permission to restore a retired epoch. The
                // exact committed group must still exist and match its exporter.
                let group=self.take_group(group_id)?;
                let valid=group.epoch().as_u64()==old.epoch
                    &&state_binding(self,&group,&hash).is_ok_and(|b|b==old.binding);
                self.put_group(group_id,group);
                if !valid{return Err(Error::DirectResetConflict);}
                return Ok(old.result(true));
            }
        }
        // The signed Welcome authenticates the recreated group. The paired
        // Commit is opaque to this invitee but its MLS framing must also
        // identify this GroupId, Commit type and preceding epoch.
        let mut commit_raw=commit;
        let paired=MlsMessageIn::tls_deserialize(&mut commit_raw)
            .map_err(|_|Error::DirectResetConflict)?
            .try_into_protocol_message().map_err(|_|Error::DirectResetConflict)?;
        if !commit_raw.is_empty() || paired.content_type()!=ContentType::Commit {
            return Err(Error::DirectResetConflict);
        }
        if paired.group_id().as_slice()!=group_id{return Err(Error::GroupMismatch);}
        let prior_epoch=paired.epoch().as_u64();
        let mut raw=welcome;
        let message=MlsMessageIn::tls_deserialize(&mut raw)
            .map_err(|_|Error::NotAWelcome)?;
        if !raw.is_empty(){return Err(Error::DirectResetConflict);}
        let welcome=match message.extract(){MlsMessageBodyIn::Welcome(w)=>w,_=>return Err(Error::NotAWelcome)};
        self.transaction(group_id,|c|{
            // Current iOS uses replace_old_group() for any newer reset; only
            // this new strict path permits replacement in Desktop. Transaction
            // rollback restores old group plus any consumed KeyPackage.
            let staged=StagedWelcome::build_from_welcome(&c.provider,&Self::join_config(),welcome)
                .map_err(|e|Error::Mls(format!("staged direct reset: {e:?}")))?
                .replace_old_group()
                .build().map_err(|e|Error::Mls(format!("direct reset welcome: {e:?}")))?;
            if staged.group_context().group_id().as_slice()!=group_id{return Err(Error::GroupMismatch);}
            if prior_epoch.checked_add(1)!=Some(staged.group_context().epoch().as_u64()){return Err(Error::DirectResetConflict);}
            let author=staged.welcome_sender().map_err(|_|Error::SenderMismatch)?;
            if author.credential().serialized_content()!=sender{return Err(Error::SenderMismatch);}
            if staged.own_leaf_node().map(|leaf|leaf.credential().serialized_content())!=Some(c.identity.as_slice()){
                return Err(Error::WelcomeRosterMismatch);
            }
            let members:Vec<Vec<u8>>=staged.members().map(|m|m.credential.serialized_content().to_vec()).collect();
            if members.len()!=2||members.iter().filter(|x|x.as_slice()==c.identity.as_slice()).count()!=1||
                members.iter().filter(|x|x.as_slice()==sender).count()!=1{
                return Err(Error::WelcomeRosterMismatch);
            }
            let group=staged.into_group(&c.provider).map_err(|e|Error::Mls(format!("direct reset join: {e:?}")))?;
            let epoch=group.epoch().as_u64();
            let binding=state_binding(c,&group,&hash)?;
            let receipt=DirectResetReceipt{seq,event:event.to_vec(),sender:sender.to_vec(),digest:hash,epoch,binding};
            let encoded=serde_json::to_vec(&receipt).map_err(|_|Error::DirectResetConflict)?;
            c.provider.storage().values.write().unwrap().insert(key,encoded);
            c.groups.insert(group_id.to_vec(),group);
            Ok(receipt.result(false))
        })
    }
}
