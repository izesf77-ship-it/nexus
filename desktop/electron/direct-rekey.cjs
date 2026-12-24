'use strict';
// Native direct reset: one durable journal entry for the in-flight operation,
// metadata receipts for applied reset events. No decrypted content/key stored.
// From iOS d2e48a66, payload.rekey===true; only checked incoming peer resets.
// The native op atomically binds receipt + MLS replacement. No raw rollback,
// deletion of state, outgoing reset or generic group membership mutation.
const crypto=require('node:crypto');
const validId=s=>typeof s==='string'&&/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(s);
const validSeq=s=>Number.isSafeInteger(s)&&s>0;
const MAX_RECEIPTS=1000;
const isReset=(chat,row)=>chat?.type==='direct'&&!chat.saved&&!chat.official&&row?.type==='mls_commit'&&row?.payload?.rekey===true;
function strictBase64(s){
 if(typeof s!=='string'||s.length>Math.ceil(1024*1024/3)*4||! /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(s))throw Error('direct reset data');
 const b=Buffer.from(s,'base64');if(!b.length||b.length>1024*1024||b.toString('base64')!==s)throw Error('direct reset data');return b;
}
function resetFacts(chat,row){
 if(!isReset(chat,row)||row.chat_id!==chat.id||row.deleted_at||row.edited_at||!validSeq(row.chat_seq)||!validId(chat.id)||!validId(row.message_id)||!validId(row.sender_id)||!validId(row.sender_device_id))throw Error('direct reset identity');
 const welcome=strictBase64(row.payload.welcome),commit=strictBase64(row.payload.commit),seq=Buffer.alloc(8);seq.writeBigUInt64BE(BigInt(row.chat_seq));
 const h=crypto.createHash('sha256');h.update('nexus.direct-rekey.receipt.v1');h.update(seq);
 for(const bytes of [Buffer.from(chat.id),Buffer.from(row.message_id),Buffer.from(row.sender_device_id),welcome,commit]){const n=Buffer.alloc(4);n.writeUInt32BE(bytes.length);h.update(n);h.update(bytes);}
 return {facts:{seq:row.chat_seq,event:row.message_id,sender:row.sender_device_id,senderUser:row.sender_id,digest:h.digest('hex')},welcome,commit};
}
function sameFact(a,b){return !!a&&!!b&&a.seq===b.seq&&a.event===b.event&&a.sender===b.sender&&a.senderUser===b.senderUser&&a.digest===b.digest;}
function knownReceipt(chat,g,row){
 try{const {facts}=resetFacts(chat,row);return Array.isArray(g?.directResets)&&g.directResets.some(r=>sameFact(r,facts));}catch{return false;}
}
function checkedRoster(chat,user,device,roster,row){
 if(!validId(user)||!validId(device)||!validId(chat?.peer?.id)||chat.peer.id==='00000000000000000000000000'||chat.peer.id===user||row.sender_id!==chat.peer.id||row.sender_device_id===device||!Array.isArray(roster)||roster.length!==2)throw Error('direct reset participants');
 const seen=new Set(),users=new Map();for(const m of roster){
  if(![user,chat.peer.id].includes(m?.user_id)||users.has(m.user_id)||!Array.isArray(m.device_ids)||m.device_ids.length>1024)throw Error('direct reset roster');
  for(const d of m.device_ids){if(!validId(d)||seen.has(d))throw Error('direct reset device');seen.add(d);}
  users.set(m.user_id,m.device_ids);
 }
 if(!users.get(user)?.includes(device)||!users.get(chat.peer.id)?.includes(row.sender_device_id))throw Error('direct reset peer not active');
}
function install(C,{fault}){
 const P=C.prototype;
 P.applyDirectReset=async function(chat,g,row,roster){
  let x;
  try{x=resetFacts(chat,row);checkedRoster(chat,this.user?.id,this.device?.id,roster,row);
   if(row.chat_seq!==g.cursor+1||g.pending||g.pendingEdit||(g.dirty&&!g.pendingDirectReset)||
      g.pendingDirectReset&&!sameFact(g.pendingDirectReset,x.facts))throw Error('direct reset order/pending');
   if(g.directResets!==undefined&&!Array.isArray(g.directResets)||g.directResets?.length>=MAX_RECEIPTS||
      g.directResets?.some(r=>r.seq>=x.facts.seq||r.event===x.facts.event))throw Error('direct reset receipt order');
  }catch{g.blocked=true;g.canSend=false;await this.onCallEpochChanged?.(chat.id,null);await this.persistCache();throw fault('Неподтверждённое обновление MLS-группы: отправка и ACK остановлены','direct_reset_conflict');}
  const {facts,welcome,commit}=x;
  g.pendingDirectReset=facts;g.dirty=true;g.canSend=false;
  await this.persistCache(); // journal MUST be durable before native operation
  // Same numeric epoch after replacement is NOT same group; retire any old call.
  await this.onCallEpochChanged?.(chat.id,null);
  try{
   const r=await this.native({op:'replaceDirect',identity:this.device.id,state:this.statePath(),key:this.device.key,group:chat.id,
    seq:facts.seq,event:facts.event,sender:facts.sender,data:welcome.toString('hex'),commit:commit.toString('hex')});
   if(!r||r.seq!==facts.seq||r.event!==facts.event||r.sender!==facts.sender||r.digest!==facts.digest||!Number.isSafeInteger(r.epoch)||r.epoch<0||typeof r.duplicate!=='boolean')throw fault('Криптоядро не подтвердило обновление MLS','direct_reset_receipt');
   const info=await this.command('groupInfo',chat.id);
   if(!info?.exists||info.epoch!==r.epoch||!Array.isArray(info.members)||info.members.length!==2||!info.members.includes(this.device.id)||!info.members.includes(row.sender_device_id))throw fault('MLS-группа не соответствует квитанции','direct_reset_receipt');
   const previous={cursor:g.cursor,resets:g.directResets};
   g.directResets=[...(g.directResets??[]),{...facts,epoch:r.epoch}];
   g.cursor=facts.seq;g.pendingDirectReset=null;g.dirty=false;g.blocked=false;g.canSend=false;
   try{await this.persistCache();}catch(e){g.cursor=previous.cursor;g.directResets=previous.resets;g.pendingDirectReset=facts;g.dirty=true;g.blocked=true;throw e;}
   return info;
  }catch(e){g.dirty=true;g.blocked=true;g.canSend=false;g.pendingDirectReset=facts;throw e;}
 };
 // After a crash, never infer success from epoch alone or regenerate a
 // Welcome. Re-fetch the same intended authoritative row and roster; exact
 // native receipt retry is idempotent even though KeyPackage was consumed.
 P.recoverPendingDirectReset=async function(chat,g){
  if(!g.pendingDirectReset)return false;
  const rows=await this.history(chat,g.cursor),row=rows[0];
  const roster=await this.request('GET','/v1/chats/'+chat.id+'/members');
  await this.applyDirectReset(chat,g,row,roster?.data);return true;
 };
 // 0.13 blocked an existing direct group BEFORE consuming a new Welcome.
 // Only recover clean (not dirty/pending) blocked state if the very next row
 // is a marked peer reset. Its independent new MLS cryptographic proof, not
 // the old group's trust, authorizes replacement.
 P.tryBlockedDirectReset=async function(chat,g){
  if(chat.type!=='direct'||chat.saved||chat.official||g.dirty||g.pending||g.pendingEdit||g.pendingDirectReset)return false;
  const rows=await this.history(chat,g.cursor),row=rows[0];
  if(!isReset(chat,row)||row.sender_id!==chat.peer?.id)return false;
  const roster=await this.request('GET','/v1/chats/'+chat.id+'/members');
  await this.applyDirectReset(chat,g,row,roster?.data);return true;
 };
}
module.exports={install,resetFacts,checkedRoster,knownReceipt,isReset};
