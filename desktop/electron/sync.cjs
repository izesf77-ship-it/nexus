'use strict';
// Durable REST outbox and ACK. No access tokens in query URLs.
// A transport receipt is NOT a read receipt or proof that MLS plaintext opened.
const messageTypes=new Set(['message.new','message.edited','message.deleted','message.reaction','chat.read','chat.delivered','chat.members']);
const callStates=new Map([['call.invite','ringing'],['call.accept','active'],['call.reject','declined'],['call.cancel','ended'],['call.end','ended']]);
function validateCall(e,chat,user,id,fault){
 const p=e.payload,expect=callStates.get(e.type),timeout=e.type==='call.end'&&p.status==='missed'&&p.end_reason==='timeout'&&p.actor_id==='';
 if(chat.type!=='direct'||chat.saved||chat.official||!chat.peer||chat.peer.id===user.id||p.peer?.id!==chat.peer.id||p.livekit!==undefined)throw fault('Событие звонка другого чата: ACK остановлен');
 id(p.call_id);id(p.initiator_id);id(p.peer.id);
 const participants=new Set([chat.peer.id,user.id]);
 const date=x=>typeof x==='string'&&Number.isFinite(Date.parse(x));
 if(!participants.has(p.initiator_id)||(!timeout&&!participants.has(p.actor_id))||(!timeout&&p.status!==expect)||p.state!==p.status||!['audio','video'].includes(p.kind)||!date(p.started_at)||e.type==='call.invite'&&(!date(p.ring_expires_at)||p.actor_id!==p.initiator_id)||e.type==='call.accept'&&(!date(p.answered_at)||p.actor_id===p.initiator_id)||e.type==='call.reject'&&(p.actor_id===p.initiator_id||p.end_reason!=='declined'||!date(p.ended_at))||e.type==='call.cancel'&&(p.actor_id!==p.initiator_id||p.end_reason!=='canceled'||!date(p.ended_at))||e.type==='call.end'&&!date(p.ended_at))throw fault('Некорректное событие звонка: ACK остановлен');
 // Never pass arbitrary extra fields into call UI or expose a token from outbox.
 const clean={call_id:p.call_id,chat_id:e.chat_id,initiator_id:p.initiator_id,actor_id:p.actor_id,kind:p.kind,status:p.status,state:p.state,started_at:p.started_at,peer:{id:chat.peer.id,display_name:String(chat.peer.display_name||chat.peer.username||'Участник')}};
 for(const k of ['ring_expires_at','answered_at','ended_at','end_reason'])if(typeof p[k]==='string')clean[k]=p[k];
 return {type:e.type,seq:e.seq,chat_id:e.chat_id,payload:clean};
}
function install(C,{id,fault}){const P=C.prototype;
P.syncUpdates=function(){return this.serial(async()=>{
 await this.restore();if(!this.user||!this.ready||!this.cache)throw fault('Нет защищённой сессии для синхронизации');
 const sync=this.cache.transport??{cursor:0,pendingAck:0};if(!Number.isSafeInteger(sync.cursor)||sync.cursor<0||!Number.isSafeInteger(sync.pendingAck)||sync.pendingAck<0||sync.pendingAck>sync.cursor)throw fault('Повреждён курсор синхронизации');
 const changed=new Set();async function ack(c){if(sync.pendingAck){const r=await c.request('POST','/v1/sync/ack',{seq:sync.pendingAck});if(r?.status!=='ok')throw fault('Доставка не подтверждена сервером');sync.pendingAck=0;await c.persistCache();}}
 this.cache.transport=sync;await ack(this);
 const result=await this.request('GET','/v1/sync?since_seq='+sync.cursor),events=result?.events??[];
 if(!Array.isArray(events)||events.length>500||!Number.isSafeInteger(result?.head_seq)||result.head_seq<sync.cursor)throw fault('Некорректная очередь событий');if(!events.length)return{changedChatIds:[],cursor:sync.cursor};
 let expected=sync.cursor+1;
 for(const e of events){if(e?.seq!==expected++||e.seq>result.head_seq||!messageTypes.has(e.type)&&!callStates.has(e.type)||!e.payload||typeof e.payload!=='object')throw fault('Неизвестный или пропущенный элемент очереди: ACK остановлен');id(e.chat_id);if(e.payload.chat_id!==e.chat_id)throw fault('Событие другого чата: ACK остановлен');
 if(messageTypes.has(e.type)){if(e.type==='message.new'||e.type==='message.edited'){id(e.payload.message_id);if(!Number.isSafeInteger(e.payload.chat_seq)||e.payload.chat_seq<1)throw fault('Некорректный номер сообщения');}changed.add(e.chat_id);}}
 await this.loadChats();
 // Validate all calls against the authenticated current roster before side effects.
 const calls=events.filter(e=>callStates.has(e.type)).map(e=>{const chat=this.chats.get(e.chat_id);if(!chat)throw fault('Событие звонка недоступного чата');return validateCall(e,chat,this.user,id,fault);});
 // Call lifecycle events are non-secret, recoverable current server state. The
 // handler is idempotent and can reconcile history after a restart. No
 // calls are dialed/accepted simply because an outbox event was received.
 for(const e of calls)if(typeof this.onCallEvent==='function')await this.onCallEvent(e);
 for(const cid of changed){const chat=this.chats.get(cid);if(!chat)throw fault('Не удалось применить событие недоступного чата');await this.sync(chat);const g=this.cache.groups[cid],messageEvents=events.filter(e=>e.chat_id===cid&&(e.type==='message.new'||e.type==='message.edited'));if(messageEvents.length){const history=await this.history(chat,Math.min(...messageEvents.map(e=>e.payload.chat_seq))-1);for(const e of messageEvents){const seq=e.payload.chat_seq;const row=history.find(r=>r.chat_seq===seq&&r.message_id===e.payload.message_id&&r.sender_id===e.payload.sender_id&&r.sender_device_id===e.payload.sender_device_id);if(!row)throw fault('Событие отсутствует в подтверждённой истории');if(require('./direct-rekey.cjs').isReset(chat,row)&&!require('./direct-rekey.cjs').knownReceipt(chat,g,row))throw fault('Обновление MLS не подтверждено атомарной квитанцией; ACK остановлен');if(chat.type!=='system'&&!chat.official&&row.type==='mls_application'&&!row.deleted_at&&!g?.items?.some(i=>i.id===row.message_id&&i.seq===seq&&i.status==='sent'&&i.senderId===row.sender_id&&i.senderDeviceId===row.sender_device_id)&&!require('./call-control.cjs').controlRow(g??{},row))throw fault('Содержимое MLS не подтверждено; ACK остановлен');if(chat.type!=='system'&&!chat.official&&(!g||g.cursor<seq||g.blocked||g.dirty))throw fault('MLS событие ещё не применено; ACK остановлен');}}}
 const previous=sync.cursor;sync.cursor=events.at(-1).seq;sync.pendingAck=sync.cursor;try{await this.persistCache();}catch(e){sync.cursor=previous;sync.pendingAck=0;throw e;}await ack(this);await this.notifyVerifiedEvents(events.filter(e=>messageTypes.has(e.type)));return{changedChatIds:[...changed],cursor:sync.cursor};
});};}
module.exports={install,validateCall};
