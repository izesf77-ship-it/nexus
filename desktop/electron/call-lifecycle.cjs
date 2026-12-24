'use strict';
// Server-backed call metadata and fail-closed MLS/LiveKit handoff. No bearer,
// recovery, MLS state, envelope or call key in history DTOs or persistent logs.
const crypto=require('node:crypto');
const ID=/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/;
const ACTIVE=new Set(['ringing','active']),STATUSES=new Set([...ACTIVE,'ended','missed','declined','busy','failed']);
const KINDS=new Set(['audio','video']),EDGE=new Set(['accept','reject','cancel','end']);
const LIVE_URL='wss://nexus.valhalla.zoomix-one.ru/livekit';
const disabledReason='Живые звонки пока отключены: обмен MLS-ключом и шифрование медиапотока должны пройти проверку Windows ↔ iPhone.';
const fail=(s,code='call_invalid')=>Object.assign(Error(s),{code});
const ident=x=>typeof x==='string'&&ID.test(x)?x:(()=>{throw fail('Неверный идентификатор звонка')})();
const date=(v,required=false)=>typeof v==='string'&&v.length<=40&&Number.isFinite(Date.parse(v))?v:required?(()=>{throw fail('Неверная дата звонка')})():undefined;
const small=(v,n)=>typeof v==='string'?v.slice(0,n):'';
function decodeCall(row,viewer){
 if(!row||typeof row!=='object'||!KINDS.has(row.kind)||!STATUSES.has(row.status))throw fail('Некорректный ответ звонка');
 const callId=ident(row.call_id),chatId=ident(row.chat_id),initiatorId=ident(row.initiator_id);ident(viewer);
 const incoming=initiatorId!==viewer;
 let peer;
 if(row.peer&&typeof row.peer.id==='string'&&ID.test(row.peer.id)&&row.peer.id!==viewer&&(!incoming||row.peer.id===initiatorId)){
  peer={id:row.peer.id,title:small(row.peer.display_name||row.peer.username,120)||'Собеседник'};
 }
 return {id:callId,chatId,initiatorId,kind:row.kind,status:row.status,startedAt:date(row.started_at,true),answeredAt:date(row.answered_at),endedAt:date(row.ended_at),ringExpiresAt:date(row.ring_expires_at),endReason:small(row.end_reason,60),incoming,peer};
}
function credentials(row,call,deviceId,now=Date.now()){
 const x=row?.livekit;ident(deviceId);
 if(!x||x.url!==LIVE_URL||x.room!==call.id||x.identity!==deviceId||typeof x.token!=='string'||x.token.length>4096||!/^[-_A-Za-z0-9]+\.[-_A-Za-z0-9]+\.[-_A-Za-z0-9]+$/.test(x.token)||!Number.isFinite(Date.parse(x.expires_at))||Date.parse(x.expires_at)<=now||Date.parse(x.expires_at)>now+610000)throw fail('Сервер не подтвердил медиасессию','call_credentials');
 // Decode only claims for binding; signature is verified by trusted SFU.
 let claims;try{claims=JSON.parse(Buffer.from(x.token.split('.')[1],'base64url').toString('utf8'));}catch{throw fail('Неверные данные медиасессии');}
 if(claims.sub!==deviceId||claims.video?.room!==call.id||claims.video?.roomJoin!==true||claims.video?.canPublish!==true||claims.video?.canSubscribe!==true||!Number.isSafeInteger(claims.exp)||claims.exp*1000<=now||claims.exp*1000>now+610000)throw fail('Сервер выдал данные для другой медиасессии');
 return {url:x.url,token:x.token,room:x.room,identity:x.identity,expiresAt:x.expires_at};
}
class Calls {
 constructor(core,{enabled=false,clock=()=>Date.now()}={}){this.core=core;this.enabled=enabled;this.clock=clock;this.owner=null;this.lease=crypto.randomBytes(16).toString('hex');this.retirementError=false;this.current=null;this.pendingStart=null;this.pendingControl=null;this.early=[];this.retired=new Set();this.key=null;this.confirmed=false;this.peerDevice=null;this.mediaSent=false;this.owned=false;this.sentEnvelope=false;this.stage='idle';this.issue='';this.handshakeAt=0;}
 account(){const owner=this.core.user?.id,device=this.core.device?.id;if(!owner||!device||!this.core.ready)throw fail('Сессия Nexus недоступна');const tag=ident(owner)+':'+ident(device);if(this.owner!==tag){this.clear();this.retired.clear();this.pendingStart=null;this.pendingControl=null;this.lease=crypto.randomBytes(16).toString('hex');this.retirementError=false;this.owner=tag;}return owner;}
 clear(){this.key?.bytes?.fill(0);this.key=null;this.confirmed=false;this.peerDevice=null;this.sentEnvelope=false;this.mediaSent=false;this.stage='idle';this.issue='';this.handshakeAt=0;this.owned=false;this.current=null;for(const x of this.early)x.envelope.fill(0);this.early=[];}
 removeKey(){this.key?.bytes?.fill(0);this.key=null;this.confirmed=false;this.peerDevice=null;this.sentEnvelope=false;this.mediaSent=false;}
 async terminate(call,issue=''){if(call?.id){this.retired.add(call.id);while(this.retired.size>1024)this.retired.delete(this.retired.values().next().value);}this.removeKey();this.owned=false;this.stage='terminal';this.issue=issue;this.current=call;for(const x of this.early)x.envelope.fill(0);this.early=[];
  if(call?.id&&this.enabled){try{const r=await this.native('callKeyRetire',call);if(r?.retired!==true)throw fail('Не подтверждено прекращение ключа');}catch{this.retirementError=true;this.issue='Медиа выключено. Защищённое хранилище не подтвердило завершение ключа; новые звонки заблокированы.';}}
 }
 requireEnabled(){if(!this.enabled)throw fail(disabledReason,'calls_unverified');if(this.retirementError)throw fail('Хранилище не подтвердило прекращение прошлого ключа; новые звонки заблокированы.','calls_retirement_failed');}
 capability(){return {enabled:this.enabled&&!this.retirementError,reason:this.enabled?(this.retirementError?'Не подтверждено завершение прошлого ключа.':undefined):disabledReason};}
 async history(before,limit=50){const me=this.account();if(before!==undefined&&before!==null)ident(before);if(!Number.isSafeInteger(limit)||limit<1||limit>100)throw fail('Неверная страница звонков');const r=await this.core.request('GET','/v1/calls/history?limit='+limit+(before?'&before='+before:''));if(!Array.isArray(r?.calls)||r.calls.length>limit||typeof r.has_more!=='boolean')throw fail('Неверная история звонков');return {calls:r.calls.map(c=>decodeCall(c,me)),hasMore:r.has_more};}
 snapshot(){return {call:this.current,stage:this.stage,issue:this.issue,mediaEpoch:this.confirmed?this.key?.epoch:undefined,capability:this.capability()};}
 async direct(chatId){const c=await this.core.lookupChat(ident(chatId));if(c.type!=='direct'||c.official||c.saved||!c.peer||ident(c.peer.id)===this.core.user.id||c.peer.blocked)throw fail('Звонок доступен только в личном чате');return c;}
 ensureBinding(call,chat){if(call.chatId!==chat.id||call.peer?.id!==chat.peer.id)throw fail('Ответ звонка не совпадает с личным чатом');}
 async adopt(call){if(this.retired.has(call.id))return;if(!ACTIVE.has(call.status)){await this.terminate(call);return;}this.current=call;if(call.status==='ringing')this.stage=call.incoming?'incoming':'outgoing';else if(!this.owned)this.stage='other-device';else {if(!this.handshakeAt)this.handshakeAt=this.clock();this.stage=this.confirmed?'secured':'handshake';}}
 async start(chatId,kind){const me=this.account();this.requireEnabled();if(!KINDS.has(kind))throw fail('Неверный тип звонка');if(this.current&&ACTIVE.has(this.current.status))throw fail('Уже есть звонок');const chat=await this.direct(chatId);await this.core.sync(chat);const g=this.core.group(chat.id);if(!g.canSend||g.blocked||g.dirty||g.pending||g.pendingDirectReset)throw fail('Сначала подтвердите защищённую переписку с собеседником','call_no_mls');if(!this.pendingStart||this.pendingStart.chatId!==chatId||this.pendingStart.kind!==kind)this.pendingStart={chatId,kind,id:crypto.randomUUID()};
 let raw;try{raw=await this.core.request('POST','/v1/chats/'+chatId+'/calls',{kind,client_call_id:this.pendingStart.id});}catch(e){if(e.code!=='network')this.pendingStart=null;throw e;}this.pendingStart=null;const c=decodeCall(raw,me);this.ensureBinding(c,chat);if(c.incoming||c.kind!==kind||this.retired.has(c.id))throw fail('Ответ не соответствует исходящему звонку');this.clear();this.owned=true;await this.adopt(c);return this.snapshot();}
 async control(callId,action){const me=this.account();ident(callId);if(!EDGE.has(action)||this.current?.id!==callId)throw fail('Звонок уже не актуален');const call=this.current;if(action==='accept'){this.requireEnabled();if(!call.incoming||call.status!=='ringing'||!call.ringExpiresAt||Date.parse(call.ringExpiresAt)<=this.clock())throw fail('Входящий звонок уже истёк');const c=await this.direct(call.chatId);this.ensureBinding(call,c);await this.core.sync(c);const g=this.core.group(c.id);if(!g.canSend||g.blocked||g.dirty||g.pending||g.pendingDirectReset)throw fail('Нет подтверждённого MLS чата');}
 else if(action==='reject'&&(!call.incoming||call.status!=='ringing')||action==='cancel'&&(call.incoming||call.status!=='ringing')||action==='end'&&call.status!=='active')throw fail('Операция не соответствует состоянию звонка');
 if(action!=='accept'){
  await this.terminate(call,'Медиа остановлено. Ожидается подтверждение сервера.');
  this.pendingControl={call,action,attempts:0};await this.retryControl(me);return this.snapshot();
 }
 const raw=await this.core.request('POST','/v1/calls/'+callId+'/'+action,{});const next=decodeCall(raw,me);if(next.id!==callId||next.chatId!==call.chatId||next.kind!==call.kind||next.initiatorId!==call.initiatorId)throw fail('Ответ другого звонка');if(next.status!=='active')throw fail('Сервер не подтвердил принятие звонка');this.owned=true;await this.adopt(next);return this.snapshot();}
 async retryControl(me){const pending=this.pendingControl;if(!pending)return;if(pending.attempts++>=3){this.pendingControl=null;this.issue='Медиа выключено, но сервер не подтвердил завершение.';return;}const {call,action}=pending;try{const raw=await this.core.request('POST','/v1/calls/'+call.id+'/'+action,{});const next=decodeCall(raw,me);if(next.id!==call.id||next.chatId!==call.chatId||next.kind!==call.kind||next.initiatorId!==call.initiatorId||ACTIVE.has(next.status))throw fail('Сервер не подтвердил прекращение звонка');this.pendingControl=null;await this.terminate(next);}catch(e){if(e.code!=='network'){this.pendingControl=null;this.issue='Медиа выключено, но сервер не подтвердил завершение.';}}}

 async event(event){try{const me=this.account(),c=decodeCall(event.payload,me);if(event.chat_id!==c.chatId)return;if(this.retired.has(c.id)){if(this.current?.id===c.id&&!ACTIVE.has(c.status)){this.pendingControl=null;await this.terminate(c);}return;}if(this.current?.id===c.id){if(!ACTIVE.has(c.status)){await this.terminate(c);return;}if(this.current.status==='active'&&c.status==='ringing')return;await this.adopt(c);}else if(this.enabled&&!this.retirementError&&c.incoming&&c.status==='ringing'&&Date.parse(c.ringExpiresAt)>this.clock()&&(!this.current||!ACTIVE.has(this.current.status))){const keep=this.early.filter(q=>q.chatId===c.chatId&&q.at+30000>this.clock()).map(q=>({...q,envelope:Buffer.from(q.envelope)}));this.clear();this.early=keep;await this.adopt(c);}}catch{/* malformed / signed-out event does not update UI */}}
 envelope(e){try{this.account();if(!this.enabled||!Buffer.isBuffer(e.envelope)||e.envelope.length<114||e.envelope.length>4096||e.envelope.subarray(0,4).toString()!=='NXEK'||e.senderId===this.core.user.id)return;ident(e.chatId);ident(e.senderId);ident(e.senderDeviceId);this.early.push({...e,envelope:Buffer.from(e.envelope),at:this.clock()});while(this.early.length>8)this.early.shift().envelope.fill(0);}catch{}}
 async epochChanged(chatId,epoch){if(this.current?.chatId!==chatId||!this.owned)return;
  if(epoch===null){const call=this.current;await this.terminate(call,'MLS-группа заменена или заблокирована. Звонок остановлен.');if(ACTIVE.has(call.status)){this.pendingControl={call,action:call.status==='active'?'end':call.incoming?'reject':'cancel',attempts:0};}return;}
  if(this.key&&epoch!==this.key.epoch){this.removeKey();this.handshakeAt=this.clock();this.stage='handshake';}
 }
 async native(op,call,extra={}){return this.core.native({op,identity:this.core.device.id,state:this.core.statePath(),key:this.core.device.key,group:call.chatId,call:call.id,lease:this.lease,...extra});}
 async prepare(call,chat){await this.core.sync(chat);if(this.retired.has(call.id)||!this.owned||this.retirementError||this.current?.id!==call.id)throw fail('Звонок завершён или MLS-группа заменена');const g=this.core.group(chat.id),info=await this.core.command('groupInfo',chat.id);if(!g.canSend||g.blocked||g.dirty||g.pending||g.pendingDirectReset||!info.exists||!Number.isSafeInteger(info.epoch))throw fail('MLS-состояние звонка недоступно');if(this.key&&this.key.epoch!==info.epoch)this.removeKey();
 if(!this.key){const result=await this.native('callKeyExport',call,{epoch:info.epoch});if(result.epoch!==info.epoch||typeof result.key!=='string'||! /^[0-9a-f]{64}$/.test(result.key))throw fail('Неверный MLS-ключ вызова');this.key={epoch:info.epoch,bytes:Buffer.from(result.key,'hex')};result.key='';}
 if(this.key&&this.confirmed){try{const checked=await this.native('callKeyCheck',call,{epoch:this.key.epoch});if(checked?.valid!==true)throw fail('Ключ не подтверждён');}catch{await this.epochChanged(call.chatId,null);throw fail('Срок ключа истёк или защищённое хранилище недоступно');}}
 if(!this.sentEnvelope){const r=await this.native('callKeyEnvelope',call,{epoch:info.epoch});if(typeof r.envelope!=='string'||r.envelope.length>8192||!/^(?:[0-9a-f]{2})+$/.test(r.envelope))throw fail('Неверный MLS-конверт');const bytes=Buffer.from(r.envelope,'hex');r.envelope='';try{await this.core.sendCallKeyEnvelopeInternal(chat.id,bytes);this.sentEnvelope=true;}finally{bytes.fill(0);}}
 // Verify only authenticated other peer's group application and same current epoch.
 const queued=this.early;this.early=[];for(const q of queued){try{if(q.at+30000<this.clock()||q.chatId!==chat.id||q.senderId!==chat.peer.id||!info.members.includes(q.senderDeviceId))continue;const r=await this.native('callKeyAccept',call,{data:q.envelope.toString('hex')});if(r.epoch===this.key.epoch&&typeof r.key==='string'&&/^[0-9a-f]{64}$/.test(r.key)){const peerKey=Buffer.from(r.key,'hex');r.key='';try{if(crypto.timingSafeEqual(peerKey,this.key.bytes)){this.confirmed=true;this.peerDevice=q.senderDeviceId;}}finally{peerKey.fill(0);}}}catch{/* stale, other call, different epoch or wrong key */}finally{q.envelope.fill(0);}}
 }
 async poll(){const me=this.account();if(!this.enabled)return this.snapshot();
 // Polling history catches ringing invites even if renderer is not on their chat.
 if(this.pendingControl){await this.retryControl(me);return this.snapshot();}if(this.retirementError)return this.snapshot();
 if(!this.current||!ACTIVE.has(this.current.status)||this.retired.has(this.current.id)){const h=await this.history(undefined,5);const incoming=h.calls.find(c=>c.incoming&&c.status==='ringing'&&!this.retired.has(c.id)&&Date.parse(c.ringExpiresAt)>this.clock());if(incoming){const ch=await this.direct(incoming.chatId);this.ensureBinding(incoming,ch);const keep=this.early.filter(q=>q.chatId===incoming.chatId&&q.at+30000>this.clock()).map(q=>({...q,envelope:Buffer.from(q.envelope)}));this.clear();this.early=keep;await this.adopt(incoming);}return this.snapshot();}
 const id=this.current.id,raw=await this.core.request('GET','/v1/calls/'+id),c=decodeCall(raw,me);const chat=await this.direct(c.chatId);this.ensureBinding(c,chat);if(c.id!==id||c.chatId!==this.current.chatId||c.initiatorId!==this.current.initiatorId||c.kind!==this.current.kind)throw fail('Изменились реквизиты звонка');await this.adopt(c);
 if(c.status==='active'&&this.owned){if(!this.confirmed&&this.handshakeAt&&this.clock()-this.handshakeAt>30000){await this.terminate(c,'Не подтверждён обмен MLS-ключом. Медиа не включалось.');this.pendingControl={call:c,action:'end',attempts:0};await this.retryControl(me);return this.snapshot();}try{await this.prepare(c,chat);if(this.confirmed)this.stage='secured';}catch{if(this.retired.has(c.id))return this.snapshot();this.removeKey();this.stage='handshake';this.issue='Не подтверждён обмен MLS-ключом.';}}
 return this.snapshot();}
 async grant(callId){this.account();this.requireEnabled();if(this.retired.has(callId)||this.current?.id!==ident(callId)||this.current.status!=='active'||!this.owned||!this.key||!this.confirmed||!this.sentEnvelope||this.mediaSent)throw fail('Медиа заблокировано до подтверждения MLS-ключа');const group=this.core.group(this.current.chatId);if(!group.canSend||group.blocked||group.dirty||group.pending||group.pendingDirectReset){await this.epochChanged(this.current.chatId,null);throw fail('MLS-переход ещё не подтверждён');}const raw=await this.core.request('GET','/v1/calls/'+callId);const call=decodeCall(raw,this.core.user.id);if(call.status!=='active'||call.id!==this.current.id||call.chatId!==this.current.chatId||call.peer?.id!==this.current.peer?.id||call.initiatorId!==this.current.initiatorId||call.kind!==this.current.kind){this.removeKey();throw fail('Медиасессия больше недоступна');}
 const info=await this.core.command('groupInfo',call.chatId);if(!info.exists||info.epoch!==this.key.epoch||!Array.isArray(info.members)||!info.members.includes(this.peerDevice)||!info.members.includes(this.core.device.id)){await this.epochChanged(call.chatId,null);throw fail('Эпоха или состав MLS изменились');}try{const checked=await this.native('callKeyCheck',call,{epoch:this.key.epoch});if(checked?.valid!==true)throw fail('Защищённое хранилище не подтвердило ключ');}catch{await this.epochChanged(call.chatId,null);throw fail('Защищённое хранилище не подтвердило ключ');}const auth=credentials(raw,call,this.core.device.id,this.clock());this.mediaSent=true;return {...auth,epoch:this.key.epoch,key:this.key.bytes.toString('hex'),kind:call.kind,peerDevice:this.peerDevice};}
}
function install(Core){const P=Core.prototype,states=new WeakMap();const get=core=>{let s=states.get(core);if(!s){s=new Calls(core);states.set(core,s);}return s;};
 P.getCallCapabilities=function(){return this.serial(async()=>{await this.restore();return get(this).capability();});};
 P.callHistory=function(before,limit){return this.serial(async()=>{await this.restore();return get(this).history(before,limit);});};
 P.pollCall=function(){return this.serial(async()=>{await this.restore();return get(this).poll();});};
 P.startCall=function(chatId,kind){return this.serial(async()=>{await this.restore();return get(this).start(chatId,kind);});};
 P.controlCall=function(callId,action){return this.serial(async()=>{await this.restore();return get(this).control(callId,action);});};
 P.callMediaGrant=function(callId){return this.serial(async()=>{await this.restore();return get(this).grant(callId);});};
 P.onCallEvent=function(e){return get(this).event(e);};
 P.onCallKeyEnvelope=function(e){get(this).envelope(e);};
 P.onCallEpochChanged=function(chat,epoch){return get(this).epochChanged(chat,epoch);};
 const signOut=P.signOut; if(typeof signOut==='function')P.signOut=async function(){await this.serial(async()=>{await this.restore();const state=states.get(this);if(state?.owned&&state.current)await state.terminate(state.current,'Выход из аккаунта');});return signOut.call(this);};
 const reset=P.resetMemory;P.resetMemory=function(){states.get(this)?.clear();states.delete(this);return reset.call(this);};
}
module.exports={Calls,decodeCall,credentials,install,LIVE_URL,disabledReason};
