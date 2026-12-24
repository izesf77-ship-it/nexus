'use strict';
// The encrypted wire content, not merely the server's client_msg_id or
// message_id, must identify any local plaintext that is reused.
const crypto=require('node:crypto');
function cipherTag(value){
 if(typeof value!=='string'||value.length<2||value.length>2*1024*1024||value.length%2!==0||!/^[a-f0-9]+$/i.test(value))return null;
 return crypto.createHash('sha256').update(Buffer.from(value,'hex')).digest('hex');
}
function sameCached(item,row){
 if(!item||row?.type!=='mls_application'||item.chatId!==row.chat_id||item.id!==row.message_id||item.seq!==row.chat_seq||item.senderId!==row.sender_id||item.senderDeviceId!==row.sender_device_id||(item.clientMsgId??null)!==(row.client_msg_id??null)||(item.replyTo??null)!==(row.reply_to??null)||item.editedAt!==(row.edited_at??undefined))return false;
 const tag=cipherTag(row.payload?.ciphertext_hex);
 return !!tag&&item._cipherTag===tag;
}
function samePending(pending,row){
 if(pending?.type!==row?.type||pending?.id!==row?.client_msg_id)return false;
 if(row.type==='mls_application'){
  const tag=cipherTag(row.payload?.ciphertext_hex);
  return !!tag&&tag===cipherTag(pending.payload?.ciphertext_hex)&&(pending.replyTo??null)===(row.reply_to??null);
 }
 if(row.type==='mls_commit')return typeof pending.payload?.commit==='string'&&pending.payload.commit===row.payload?.commit&&(pending.payload.welcome??'')===(row.payload?.welcome??'')&&(pending.payload.rekey===true)===(row.payload?.rekey===true);
 return false;
}
module.exports={cipherTag,sameCached,samePending};
