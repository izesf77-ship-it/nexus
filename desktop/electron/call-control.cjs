'use strict';
// An MLS-authenticated binary call-control message is never chat content.
// Route only current valid envelopes whose group ID matches the MLS group.
const crypto=require('node:crypto');
const magic=Buffer.from('NXEK');
const looksLike=b=>Buffer.isBuffer(b)&&b.length>=4&&b.subarray(0,4).equals(magic);
function header(b){
 if(!looksLike(b)||b[4]!==1||b[5]!==1||b.length<114||b.length>512)return null;
 const gl=b.readUInt16BE(14),cl=b.readUInt16BE(16);if(gl!==26||cl!==26||b.length!==18+gl+cl+96)return null;
 const chatId=b.subarray(18,18+gl).toString('latin1'),callId=b.subarray(18+gl,18+gl+cl).toString('latin1');
 const id=/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/;if(!id.test(chatId)||!id.test(callId))return null;
 return {chatId,callId};
}
function tag(cipher){return crypto.createHash('sha256').update(cipher).digest('hex');}
function controlRow(g,row){
 return g.controls?.some(r=>r.id===row.message_id&&r.seq===row.chat_seq&&r.senderId===row.sender_id&&r.senderDeviceId===row.sender_device_id&&(row.deleted_at||typeof row.payload?.ciphertext_hex==='string'&&/^[a-f0-9]+$/i.test(row.payload.ciphertext_hex)&&row.payload.ciphertext_hex.length%2===0&&tag(Buffer.from(row.payload.ciphertext_hex,'hex'))===r.cipherTag))===true;
}
function remember(g,row,cipherTag){
 const fact={id:row.message_id,seq:row.chat_seq,senderId:row.sender_id,senderDeviceId:row.sender_device_id,cipherTag};
 g.controls??=[];if(!g.controls.some(r=>r.id===fact.id&&r.seq===fact.seq&&r.senderId===fact.senderId&&r.senderDeviceId===fact.senderDeviceId&&r.cipherTag===fact.cipherTag)){if(g.controls.length>=20000)throw Error('Call control journal limit');g.controls.push(fact);}
}
function install(C,{id,fault,fromHex}){
 const P=C.prototype;
 P.routeCallControl=async function(chat,g,row,hex){const b=fromHex(hex);try{if(!looksLike(b))return false;const h=header(b);if(h?.chatId===chat.id&&chat.type==='direct'&&!chat.saved&&row.sender_id===chat.peer?.id&&typeof this.onCallKeyEnvelope==='function'){try{await this.onCallKeyEnvelope({chatId:chat.id,senderId:row.sender_id,senderDeviceId:row.sender_device_id,envelope:b});}catch{/* verified control stays hidden; call layer must fail closed */}}remember(g,row,tag(fromHex(row.payload.ciphertext_hex)));return true;}finally{b.fill(0);}};
 P.sendCallKeyEnvelopeInternal=async function(cid,envelope){
  const chat=await this.lookupChat(id(cid));const h=header(envelope);if(!h||h.chatId!==cid||chat.type!=='direct'||chat.saved||chat.official||!this.ready)throw fault('Неверный служебный конверт звонка');
  const g=this.group(cid);await this.sync(chat);if(g.pending?.control===true){await this.postPending(chat,g);await this.sync(chat);}
  if(!g.canSend||g.pending||g.pendingEdit||g.blocked||g.dirty)throw fault('MLS-группа звонка не готова');
  await this.mutate(g,async()=>{const enc=await this.command('encrypt',cid,envelope);g.pending={type:'mls_application',control:true,id:crypto.randomUUID(),payload:{ciphertext_hex:fromHex(enc.data).toString('hex')}};});g.dirty=false;await this.persistCache();await this.postPending(chat,g);
 };
 P.sendCallKeyEnvelope=function(cid,envelope){return this.serial(()=>this.sendCallKeyEnvelopeInternal(cid,envelope));};
}
module.exports={install,looksLike,header,controlRow,remember,tag};
