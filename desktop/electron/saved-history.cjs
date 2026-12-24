'use strict';
// iOS CryptoPrimitives.swift SavedHistory: account-scoped, not MLS forward
// secrecy. No raw account seed is retained after successful recovery login.
const crypto=require('node:crypto');
const MAGIC=Buffer.from('NXSV01');
function rootFor(seed,owner){if(!Buffer.isBuffer(seed)||seed.length!==32||typeof owner!=='string'||!owner)throw Error('Invalid saved history account');return Buffer.from(crypto.hkdfSync('sha256',seed,Buffer.from(owner),Buffer.from('nexus.saved.history.v1'),32));}
const recognizes=b=>Buffer.isBuffer(b)&&b.length>=MAGIC.length&&b.subarray(0,MAGIC.length).equals(MAGIC);
function context(owner,cid){return Buffer.concat([MAGIC,Buffer.from(owner+'|'+cid)]);}
function seal(root,owner,cid,plain,nonce=crypto.randomBytes(12)){
 if(!Buffer.isBuffer(root)||root.length!==32||!cid||!owner||nonce.length!==12)throw Error('Invalid saved history key/context');
 const enc=crypto.createCipheriv('chacha20-poly1305',root,nonce,{authTagLength:16});enc.setAAD(context(owner,cid));return Buffer.concat([MAGIC,nonce,enc.update(plain),enc.final(),enc.getAuthTag()]);
}
function open(root,owner,cid,sender,blob){
 if(!Buffer.isBuffer(root)||root.length!==32||!cid||sender!==owner||!recognizes(blob)||blob.length<34)return null;
 try{const dec=crypto.createDecipheriv('chacha20-poly1305',root,blob.subarray(6,18),{authTagLength:16});dec.setAAD(context(owner,cid));dec.setAuthTag(blob.subarray(-16));return Buffer.concat([dec.update(blob.subarray(18,-16)),dec.final()]);}catch{return null;}
}
function install(C,{id,fault,fromHex,plainMessage,publicMessage,unavailable}){
 const P=C.prototype;
 P.validSavedChat=function(chat){return !!this.user&&chat?.saved===true&&chat.type==='group'&&!chat.official&&chat.created_by===this.user.id&&chat.member_count===1&&chat.my_role==='owner'&&!chat.peer;};
 P.requireSavedChat=function(chat){if(!this.validSavedChat(chat))throw fault('Сервер подтвердил неправильное Избранное');};
 P.savedMessages=function(){return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');const chat=await this.request('POST','/v1/chats/saved',{});id(chat?.id);this.requireSavedChat(chat);this.chats.set(chat.id,chat);return this.mapChat(chat);});};
 P.sealApplication=async function(chat,plain){if(chat.saved===true){this.requireSavedChat(chat);if(!this.savedRoot)throw fault('Для Избранного войдите заново с ключом восстановления');return seal(this.savedRoot,this.user.id,chat.id,plain);}return fromHex((await this.command('encrypt',chat.id,plain)).data);};
 P.savedRow=function(chat,row){
  this.requireSavedChat(chat);
  if(row.chat_id!==chat.id||row.sender_id!==this.user.id||row.type!=='mls_application')return null;
  id(row.message_id);id(row.sender_device_id);
  if(row.deleted_at)return this.messageView(row,chat,'Сообщение удалено','sent');
  let raw,data;
  try{raw=fromHex(row.payload?.ciphertext_hex);data=open(this.savedRoot,this.user.id,chat.id,row.sender_id,raw);if(!data||require('./call-control.cjs').looksLike(data))return this.messageView(row,chat,unavailable,'encrypted');const decoded=plainMessage(data.toString('hex'));const item=this.messageView(row,chat,decoded.text,'sent');if(decoded.media)item._media=decoded.media;if(decoded.media?.kind==='sticker'&&decoded.stickerPack)item._stickerPack=decoded.stickerPack;if(decoded.forwardedFrom)item.forwardedFrom=decoded.forwardedFrom;item._cipherTag=crypto.createHash('sha256').update(raw).digest('hex');return item;}catch{return this.messageView(row,chat,unavailable,'encrypted');}finally{data?.fill(0);}
 };
 P.syncSaved=async function(chat){
  this.requireSavedChat(chat);const g=this.group(chat.id);if(g.dirty||g.blocked)throw fault('Локальное состояние Избранного заблокировано');g.canSend=false;
  // Unlike MLS, NXSV01 may be reopened on every owner device after recovery.
  // Refresh recent rows (edits/delete metadata), then all new rows; no MLS replay.
  const roster=await this.request('GET','/v1/chats/'+chat.id+'/members');if(!Array.isArray(roster?.data)||roster.data.length!==1||roster.data[0].user_id!==this.user.id||!Array.isArray(roster.data[0].device_ids)||!roster.data[0].device_ids.map(id).includes(this.device.id))throw fault('Некорректный состав Избранного');
  const recent=await this.request('GET','/v1/chats/'+chat.id+'/messages?limit=200');
  if(!Array.isArray(recent?.messages)||recent.messages.length>200)throw fault('Некорректная история Избранного');
  const rows=await this.history(chat,g.cursor),all=new Map(),seqById=new Map();
  // Overlap between two HTTP pages is expected. Duplicate sequences inside a
  // page or a changed identity/account binding across pages are not.
  for(const page of [recent.messages,rows]){
   const seen=new Set();for(const r of page){if(r.chat_id!==chat.id||r.sender_id!==this.user.id||!Number.isSafeInteger(r.chat_seq)||r.chat_seq<=0||seen.has(r.chat_seq))throw fault('Неверная история Избранного');seen.add(r.chat_seq);id(r.message_id);id(r.sender_device_id);
    const previous=all.get(r.chat_seq),previousSeq=seqById.get(r.message_id),cached=g.items.find(i=>i.id===r.message_id||i.seq===r.chat_seq);if(previous&&(previous.message_id!==r.message_id||previous.sender_device_id!==r.sender_device_id)||previousSeq!==undefined&&previousSeq!==r.chat_seq||cached&&(cached.id!==r.message_id||cached.seq!==r.chat_seq||cached.senderId!==r.sender_id||cached.senderDeviceId!==r.sender_device_id))throw fault('Изменена привязка сообщения Избранного');
    seqById.set(r.message_id,r.chat_seq);all.set(r.chat_seq,r);
   }
  }
  let failed=false;
  for(const row of [...all.values()].sort((a,b)=>a.chat_seq-b.chat_seq)){
   if(!Number.isSafeInteger(row.chat_seq)||row.chat_seq<=0)throw fault('Некорректный порядок Избранного');
   const item=this.savedRow(chat,row);if(!item)throw fault('Некорректный отправитель Избранного');
   if(item.status!=='sent'){failed=true;}else if(g.pending?.type==='mls_application'&&g.pending.id===row.client_msg_id&&g.pending.payload.ciphertext_hex===row.payload?.ciphertext_hex&&row.sender_device_id===this.device.id)g.pending=null;
   if(g.pendingEdit?.mid===item.id&&g.pendingEdit.ciphertext===row.payload?.ciphertext_hex&&item.status==='sent')g.pendingEdit=null;
   const existing=g.items.findIndex(i=>i.id===item.id);if(existing>=0)g.items[existing]=item;else g.items.push(item);
   if(row.chat_seq>g.cursor&&item.status==='sent'&&!failed)g.cursor=row.chat_seq;
  }
  g.items.sort((a,b)=>a.seq-b.seq);if(g.items.length>500)g.items.splice(0,g.items.length-500);
  g.canSend=!!this.savedRoot&&!failed;await this.persistCache();return g.items.slice(-200).map(i=>publicMessage(i,chat));
 };
}
module.exports={install,rootFor,seal,open,recognizes};
