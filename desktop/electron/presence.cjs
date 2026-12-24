'use strict';
// Separate ephemeral channel; never consumes durable outbox sequence or persists
// contact activity. Socket ticket acquired only within authenticated main process.
const TTL=20000, TYPING_TTL=8000, RETRY=15000;
const kinds=new Set(['text','voice','photo','none']);
const validId=v=>typeof v==='string'&&/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(v);
const coarse=new Set(['recently','today','week','long_ago']);
function validDate(v,now){
 return typeof v==='string'&&/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(v)&&Number.isFinite(Date.parse(v))&&Date.parse(v)<=now+5000;
}
function readPresence(raw,uid,now=Date.now()){
 if(!raw||raw.user_id!==uid||!validId(uid)||!['online','offline'].includes(raw.status))return null;
 const lastSeenAt=validDate(raw.last_seen_at,now)?raw.last_seen_at:undefined;
 const lastSeenCoarse=coarse.has(raw.last_seen_coarse)?raw.last_seen_coarse:undefined;
 // A hidden/blocked offline response with no detail is not evidence of activity.
 if(raw.status!=='online'&&!lastSeenAt&&!lastSeenCoarse)return null;
 return {userId:uid,status:raw.status,lastSeenAt,lastSeenCoarse};
}
function privacyDTO(p,self,fault){
 if(!p||!['all','contacts','nobody'].includes(p.privacy)||!Array.isArray(p.allow)||!Array.isArray(p.never)||p.allow.length+p.never.length>500)throw fault('Неверные настройки приватности');
 const all=[...p.allow,...p.never];
 if(all.some(v=>!validId(v)||v===self)||new Set(all).size!==all.length)throw fault('Неверные исключения приватности');
 return {privacy:p.privacy,allow:[...p.allow],never:[...p.never]};
}
class PresenceSession{
 constructor(core,{now=Date.now,Socket=globalThis.WebSocket}={}){this.core=core;this.now=now;this.Socket=Socket;this.socket=null;this.ready=false;this.owner=null;this.nextAttempt=0;this.nextPoll=0;this.chat=null;this.peer=null;this.presence=null;this.typing=null;this.heartbeat=null;this.openTimer=null;this.lastSent=null;this.closed=false;}
 setActive(chat){
  const cid=chat?.id||null,peer=chat?.type==='direct'&&validId(chat?.peer?.id)&&chat.peer.blocked!==true?chat.peer.id:null;
  if(this.chat!==cid||this.peer!==peer){this.send(this.chat,'none');this.chat=cid;this.peer=peer;this.typing=null;this.presence=null;this.nextPoll=0;}
 }
 stop(){this.closed=true;this.clear(true);this.owner=null;}
 clear(close=false){const socket=this.socket;this.socket=null;this.ready=false;this.presence=null;this.typing=null;this.lastSent=null;this.nextPoll=0;clearInterval(this.heartbeat);clearTimeout(this.openTimer);this.heartbeat=null;this.openTimer=null;if(close)try{socket?.close()}catch{}}
 async ensure(){
  if(this.closed||!this.core.user||this.socket||!this.Socket||this.now()<this.nextAttempt)return;
  const owner=this.core.user.id;this.owner=owner;this.nextAttempt=this.now()+RETRY;
  try{
   const r=await this.core.request('POST','/v1/ws-ticket');
   if(this.closed||this.core.user?.id!==owner||!r||typeof r.ticket!=='string'||!r.ticket||r.ticket.length>1024)return;
   const addr=new URL('/v1/ws/presence',this.core.base);addr.protocol=addr.protocol==='https:'?'wss:':'ws:';addr.searchParams.set('ticket',r.ticket);
   const socket=new this.Socket(addr.href);this.socket=socket;
   const alive=()=>!this.closed&&this.socket===socket&&this.core.user?.id===owner;
   const fail=()=>{if(alive())this.clear(true)};
   this.openTimer=setTimeout(fail,10000);this.openTimer.unref?.();
   socket.addEventListener('message',e=>{
    if(!alive()||typeof e.data!=='string'||e.data.length>8192)return;
    try{this.receive(JSON.parse(e.data),owner)}catch{}
   });
   socket.addEventListener('close',fail);socket.addEventListener('error',fail);
  }catch{this.clear(true)}
 }
 receive(f,owner){
  if(!f||typeof f!=='object')return;
  if(f.type==='ready'){
   if(f.user_id!==owner||!Number.isInteger(f.heartbeat_seconds)||f.heartbeat_seconds<10||f.heartbeat_seconds>300){this.clear(true);return}
   clearTimeout(this.openTimer);clearInterval(this.heartbeat);this.ready=true;this.nextPoll=0;
   // Match server heartbeat and limit socket silence; close on send failures.
   this.ping();this.heartbeat=setInterval(()=>this.ping(),Math.max(5000,Math.floor(f.heartbeat_seconds*250)));this.heartbeat.unref?.();return;
  }
  if(!this.ready)return;
  const now=this.now();
  if(f.type==='presence'&&this.peer&&f.user_id===this.peer){this.presence=null;const data=readPresence(f,this.peer,now);if(data)this.presence={...data,expiresAt:now+TTL};}
  if(f.type==='typing'&&f.chat_id===this.chat&&validId(f.user_id)&&f.user_id!==owner&&(!this.peer||f.user_id===this.peer)){
   if(f.action==='stop'||f.kind==='none'){if(this.typing?.userId===f.user_id)this.typing=null;return;}
   if(!kinds.has(f.kind)||f.kind==='none'||f.action&&f.action!=='start'||typeof f.expires_at!=='string')return;
   const until=Date.parse(f.expires_at);if(!Number.isFinite(until)||until<=now||until>now+TYPING_TTL)return;
   this.typing={userId:f.user_id,kind:f.kind,expiresAt:until};
  }
 }
 ping(){if(!this.ready)return;try{this.socket.send(JSON.stringify({type:'presence_ping'}))}catch{this.clear(true)}}
 send(cid,kind){
  if(!this.ready||!validId(cid)||!kinds.has(kind)||cid!==this.chat)return false;
  const now=this.now(),last=this.lastSent;
  if(kind==='none'&&(!last||last.kind==='none'||last.chat!==cid))return false;
  if(last&&last.chat===cid&&last.kind===kind&&now-last.at<1800)return true;
  try{this.socket.send(JSON.stringify({type:'typing',chat_id:cid,kind}));this.lastSent={chat:cid,kind,at:now};return true}catch{this.clear(true);return false}
 }
 async snapshot(){
  await this.ensure();
  const now=this.now(),peer=this.peer;
  if(peer&&now>=this.nextPoll){
   this.nextPoll=now+TTL-5000;
   try{const p=readPresence(await this.core.request('GET','/v1/users/'+peer+'/presence'),peer,this.now());if(this.peer===peer&&!this.closed)this.presence=p?{...p,expiresAt:this.now()+TTL}:null}
   catch{this.presence=null;}
  }
  return {presence:this.presence&&this.presence.expiresAt>this.now()?this.presence:null,typing:this.ready&&this.typing&&this.typing.expiresAt>this.now()?this.typing:null};
 }
}
function install(C,{id,fault,SYSTEM_ID}){
 const P=C.prototype;
 const reset=P.resetMemory;P.resetMemory=function(){this.presenceSession?.stop();this.presenceSession=null;return reset.call(this)};
 // Status derives from the current authenticated roster and the already
 // confirmed sender/device binding; never from cached message text.
 const refreshMetadata=P.refreshRecentMetadata;
 P.refreshRecentMetadata=async function(chat,g,roster){
  await refreshMetadata.call(this,chat,g,roster);
  for(const item of g.items??[]){
   if(g.blocked||g.dirty||item.status!=='sent'){item.senderVerified=false;continue}
   const member=Array.isArray(roster)?roster.find(m=>m.user_id===item.senderId&&Array.isArray(m.device_ids)&&m.device_ids.includes(item.senderDeviceId)):null;
   if(chat.type==='group'){
    item.senderVerified=member?.verified===true;
    if(typeof member?.display_name==='string'&&member.display_name)item.senderName=member.display_name;
   }else if(chat.type==='direct'){
    item.senderVerified=item.mine?this.user?.verified===true:member!=null&&chat.peer?.id===item.senderId&&chat.peer?.verified===true;
   }
  }
 };

 const wrap=fn=>function(...args){return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');return fn.call(this,...args);})};
 P.getPresencePrivacy=wrap(async function(){return privacyDTO(await this.request('GET','/v1/privacy/presence'),this.user.id,fault)});
 P.setPresencePrivacy=wrap(async function(p){const data=privacyDTO(p,this.user.id,fault);return privacyDTO(await this.request('PUT','/v1/privacy/presence',data),this.user.id,fault)});
 P.presenceSnapshot=wrap(async function(cid){
  let chat=null;
  if(cid!==null&&cid!==undefined){id(cid);const found=this.chats.get(cid);if(found&&['direct','group'].includes(found.type)&&!found.official&&!found.saved&&found.peer?.id!==SYSTEM_ID&&found.peer?.blocked!==true&&(found.type==='group'||validId(found.peer?.id)))chat=found;}
  this.presenceSession??=new PresenceSession(this);this.presenceSession.setActive(chat);
  return this.presenceSession.snapshot();
 });
 P.sendTyping=function(cid,kind){const queuedAt=Date.now();return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');id(cid);if(!kinds.has(kind))throw fault('Неподдерживаемое действие');if(kind!=='none'&&Date.now()-queuedAt>4000)return false;const chat=this.chats.get(cid);if(!chat||!['direct','group'].includes(chat.type)||chat.official||chat.saved||chat.peer?.id===SYSTEM_ID||chat.peer?.blocked===true||!this.ready||chat.type==='direct'&&!validId(chat.peer?.id))return false;return this.presenceSession?.send(cid,kind)??false})};
 P.stopPresence=function(){this.presenceSession?.stop();this.presenceSession=null};
}
module.exports={install,PresenceSession,readPresence,privacyDTO};
