'use strict';
const crypto=require('node:crypto'),wire=require('./sticker-pack-crypto.cjs');
const MAX_PACKS=25,BUILTIN={
 'builtin-emotions':{title:'Эмоции',emojis:['😀','😂','😍','😎','🤔','😴','😭','🤩'],color:'#FFE7A8'},
 'builtin-reactions':{title:'Реакции',emojis:['👍','❤️','🔥','🎉','👏','💯','🙏','✨'],color:'#FFD7E2'},
 'builtin-animals':{title:'Животные',emojis:['🐱','🐶','🐼','🦊','🐸','🐝','🦄','🐙'],color:'#CFEFDA'},
 'builtin-food':{title:'Еда',emojis:['🍕','🍔','🍟','🍩','☕️','🍓','🍿','🥑'],color:'#FFDCC2'}
};
function catalog(){return Object.entries(BUILTIN).map(([id,p])=>({id,title:p.title,role:'builtin',revision:1,available:true,items:p.emojis.map((emoji,i)=>({id:id+'-'+String(i+1).padStart(2,'0'),emoji,color:p.color}))}))}
function accountScope(c){return crypto.createHash('sha256').update(c.base+'|'+wire.ownerID(c.user.id)).digest('hex')}
const indexName=c=>'sticker-packs-'+accountScope(c)+'.bin';
const keyName=c=>'sticker-sync-key-'+accountScope(c)+'.bin';
const fileName=(c,p)=>'sticker-pack-'+accountScope(c)+'-'+wire.packID(p)+'.bin';
async function state(c){const s=await c.storage.load(indexName(c));if(s==null)return{ids:[],favorites:[],recent:[]};if(!Array.isArray(s.ids)||s.ids.length>MAX_PACKS||new Set(s.ids).size!==s.ids.length||!Array.isArray(s.favorites)||s.favorites.length>100||!Array.isArray(s.recent)||s.recent.length>100)throw Error('Повреждённая коллекция стикеров');s.ids.forEach(wire.packID);return s}
async function accountKey(c){const k=await c.storage.load(keyName(c));if(!k?.key)throw Error('Для синхронизации стикерпаков повторно войдите по ключу восстановления');return wire.b64(k.key,32)}
async function record(c,p){const r=await c.storage.load(fileName(c,p));if(!r||!['owner','saved'].includes(r.role)||r.manifest?.id!==p)throw Error('Набор не найден');r.manifest=wire.manifest(r.manifest);const b=wire.b64(r.key,32);b.fill(0);return r}
function view(r){return{id:r.manifest.id,title:r.manifest.title,author:r.manifest.author,role:r.role,revision:r.revision,available:r.available!==false,items:r.manifest.stickers.map(s=>({id:s.id,mime:s.mime,size:Buffer.from(s.data,'base64').length}))}}
async function store(c,s,r){const p=r.manifest.id;if(!s.ids.includes(p)&&s.ids.length>=MAX_PACKS)throw Error('Лимит 25 наборов на устройстве');await c.storage.write(fileName(c,p),r);if(!s.ids.includes(p)){s.ids.push(p);await c.storage.write(indexName(c),s)}}
async function raw(c,method,path,headers={},body,max=wire.MAX_BUNDLE,retry=true){
 if(!c.tokens?.access_token||!c.device)throw Error('Войдите в Nexus');
 const r=await c.fetch(c.base+path,{method,headers:{'Authorization':'Bearer '+c.tokens.access_token,'X-Device-Id':c.device.id,'X-Request-Id':crypto.randomUUID(),...headers},body,redirect:'error',cache:'no-store',signal:AbortSignal.timeout(60000)});
 if(r.status===401&&retry){await c.refresh();return raw(c,method,path,headers,body,max,false)}
 if(!r.ok)throw Error('Сервер отклонил операцию набора ('+r.status+')');
 if(Number(r.headers.get('content-length'))>max)throw Error('Слишком большой набор');
 const chunks=[];let total=0;for await(const chunk of r.body??[]){total+=chunk.byteLength;if(total>max)throw Error('Слишком большой набор');chunks.push(Buffer.from(chunk))}
 return {bytes:Buffer.concat(chunks,total),headers:r.headers};
}
function path(p,suffix=''){return '/v1/sticker-packs/'+wire.packID(p)+suffix}
async function download(c,p,k,cap){
 const r=await raw(c,'GET',path(p,'/bundle'),cap?{'X-Nexus-Pack-Token':wire.token(cap)}:{});
 const rev=wire.revision(Number(r.headers.get('x-nexus-pack-revision'))),owner=wire.ownerID(r.headers.get('x-nexus-pack-owner'));
 const hash=wire.b64(r.headers.get('x-content-sha256'),32),actual=crypto.createHash('sha256').update(r.bytes).digest();
 if(!crypto.timingSafeEqual(hash,actual))throw Error('Хеш набора не совпадает');
 const manifest=wire.openManifest(r.bytes,k,p);if(manifest.authorID&&manifest.authorID!==owner)throw Error('Владелец набора не совпадает');
 if(manifest.revision!==rev)throw Error('Ревизия набора не совпадает');
 return {manifest,revision:rev,owner}
}
async function publish(c,r,expected){
 if(r.role!=='owner'||r.manifest.authorID!==c.user.id)throw Error('Изменять набор может только владелец');
 const key=wire.b64(r.key,32),a=await accountKey(c);try{
 const body=wire.sealManifest(r.manifest,key),wrap=wire.wrapPackKey(key,a,c.user.id,r.manifest.id);
 const tokenHash=crypto.createHash('sha256').update(wire.token(r.manifest.shareToken)).digest();
 const response=await raw(c,'PUT',path(r.manifest.id,'/bundle'),{'Content-Type':'application/octet-stream','X-Nexus-Pack-Token-Hash':tokenHash.toString('base64'),'X-Nexus-Pack-Key-Wrap':wrap.toString('base64'),'X-Nexus-Pack-Expected-Revision':String(expected)},body,65536);
 const j=JSON.parse(response.bytes.toString('utf8'));if(j.pack_id!==r.manifest.id||j.revision!==r.manifest.revision)throw Error('Сервер подтвердил другой набор');if(j.bundle_sha256!==undefined&&j.bundle_sha256!==crypto.createHash('sha256').update(body).digest('base64'))throw Error('Хеш набора не совпадает');r.revision=j.revision;r.available=true;return r;
 }finally{key.fill(0);a.fill(0)}
}
function stickerSourceId(v){if(typeof v!=='string'||!/^([a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12})$/.test(v))throw Error('Неверный ID стикера');return v}
async function localSticker(c,sid){
 stickerSourceId(sid);const list=await c.storage.load('stickers-'+wire.ownerID(c.user.id)+'.bin');if(!Array.isArray(list))throw Error('Стикеры не найдены');
 const m=list.find(x=>x.id===sid),f=await c.storage.load('sticker-'+wire.ownerID(c.user.id)+'-'+sid+'.bin');if(!f?.bytes||!m)throw Error('Стикер не найден');
 const b=wire.b64(f.bytes,1,wire.MAX_STICKER);try{return{id:sid,mime:m.mime,data:b.toString('base64')}}finally{b.fill(0)}
}
function install(C,{id,fault}){
 const P=C.prototype,wrap=fn=>function(...args){return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');return fn.call(this,...args)})};
 require('./public-stickers.cjs').install(P,wrap,accountScope,accountKey);
 P.rememberStickerPackSyncKey=async function(seed,userID){if(this.user?.id!==userID)throw Error('Аккаунт не совпадает');const k=wire.accountSyncKey(seed,userID);try{await this.storage.write(keyName(this),{key:k.toString('base64')})}finally{k.fill(0)}};
 P.listStickerPacks=wrap(async function(){const s=await state(this),custom=[];for(const p of s.ids)custom.push(view(await record(this,p)));return{packs:[...catalog(),...custom],favorites:s.favorites,recent:s.recent}});
 // Called outside serialized RPC wrapper by dedicated message sending route.
 P.stickerReferenceForSend=async function(meta,bytes,mime){
  if(!meta)return undefined;
  if(typeof meta.packId!=='string')throw fault('Неверный стикерпак');
  if(meta.packId.startsWith('builtin-public-'))return require('./public-stickers.cjs').reference(this,accountScope(this),meta,bytes,mime);
  const item=wire.stickerID(meta.stickerId),builtin=catalog().find(p=>p.id===meta.packId);
  let ref;
  if(builtin){if(!builtin.items.some(s=>s.id===item)||!['image/png','image/jpeg'].includes(mime))throw fault('Неверный встроенный стикер');ref=wire.ref({v:1,id:builtin.id,title:builtin.title,builtIn:true,revision:1,stickerIDs:builtin.items.map(s=>s.id)})}
  else {const r=await record(this,wire.packID(meta.packId)),s=r.manifest.stickers.find(s=>s.id===item);if(!s||s.mime!==mime||!Buffer.from(s.data,'base64').equals(bytes))throw fault('Стикер не совпадает с набором');ref=wire.ref({v:1,id:r.manifest.id,title:r.manifest.title,author:r.manifest.author,authorID:r.manifest.authorID,revision:r.manifest.revision,builtIn:false,stickerIDs:r.manifest.stickers.map(s=>s.id),...(r.revision>0&&r.available!==false?{key:r.key,token:r.manifest.shareToken}:{} )})}
  if(!ref)throw fault('Некорректная ссылка на набор');
  return ref
 };
 P.getStickerPackItem=wrap(async function(pack,item){const r=await record(this,wire.packID(pack)),b=r.manifest.stickers.find(s=>s.id===wire.stickerID(item));if(!b)throw Error('Стикер не найден');return{name:'sticker.'+(b.mime==='image/png'?'png':'jpg'),mime:b.mime,bytes:new Uint8Array(wire.b64(b.data,1,wire.MAX_STICKER))}});
 P.stickerPackAction=wrap(async function(action,p={}){
  const s=await state(this);
  // Local source JPEG/PNG stickers remain account-scoped in existing storage.
  if(action==='create'){
   if(s.ids.length>=MAX_PACKS)throw Error('Лимит 25 наборов на устройстве');
   const title=wire.label(p.title,true),entries=p.stickers;if(!Array.isArray(entries)||!entries.length||entries.length>50)throw Error('Выберите до 50 локальных стикеров');
   const stickers=[];for(const sid of entries)stickers.push(await localSticker(this,sid));
   const r={role:'owner',revision:0,available:false,key:crypto.randomBytes(32).toString('base64'),manifest:wire.manifest({v:1,id:crypto.randomUUID(),title,author:this.user.displayName||this.user.username,authorID:this.user.id,revision:1,createdAt:Date.now()/1000,shareToken:crypto.randomBytes(32).toString('base64url'),stickers})};
   await store(this,s,r);return view(r)
  }
  if(action==='sync'){
   const a=await accountKey(this);try{
   const j=await this.request('GET','/v1/sticker-packs/saved');if(!Array.isArray(j?.packs)||j.packs.length>MAX_PACKS)throw Error('Слишком большая коллекция');
   for(const p of j.packs){const pack=wire.packID(p.pack_id),owner=wire.ownerID(p.owner_id),rev=wire.revision(p.revision);if(!['owner','saved'].includes(p.role)||(p.role==='owner')!==(owner===this.user.id)||typeof p.available!=='boolean')throw Error('Некорректная коллекция');const local=s.ids.includes(pack)?await record(this,pack):null;
    if(local?.revision>rev)throw Error('Сервер предложил старую ревизию набора');if(local?.revision===rev&&local.available===p.available)continue;if(!p.available){if(local){local.available=false;await store(this,s,local)}continue}
    const k=wire.unwrapPackKey(wire.b64(p.key_wrap,60),a,this.user.id,pack);try{const d=await download(this,pack,k);if(d.owner!==owner||d.revision!==rev)throw Error('Набор обновился, повторите синхронизацию');await store(this,s,{role:p.role,revision:rev,available:true,key:k.toString('base64'),manifest:d.manifest})}finally{k.fill(0)}
   }
   return true
   }finally{a.fill(0)}
  }
  if(action==='saveMessagePack'){
   const chat=await this.lookupChat(id(p.chatId));await this.sync(chat);const g=this.cache?.groups?.[chat.id];if(!g||g.blocked||g.dirty)throw Error('Набор недоступен');
   const item=g.items.find(m=>m.id===id(p.messageId)&&m.chatId===chat.id&&m.status==='sent'&&!m.deletedAt),r=wire.ref(item?._stickerPack);
   if(!r||r.builtIn||!r.key||!r.token)throw Error('Нет доступного набора в сообщении');if(!s.ids.includes(r.id)&&s.ids.length>=MAX_PACKS)throw Error('Лимит 25 наборов');
   const a=await accountKey(this),k=wire.b64(r.key,32);try{const d=await download(this,r.id,k,r.token);if(r.authorID&&r.authorID!==d.owner||d.revision<r.revision)throw Error('Набор изменён или подменён');const wrapped=wire.wrapPackKey(k,a,this.user.id,r.id);const j=await this.request('POST',path(r.id,'/save'),{token:r.token,key_wrap:wrapped.toString('base64')});if(j.pack_id!==r.id||j.owner_id!==d.owner||j.revision!==d.revision||!['owner','saved'].includes(j.role))throw Error('Сервер подтвердил другой набор');await store(this,s,{role:j.role,revision:d.revision,available:true,key:r.key,manifest:d.manifest});return true}finally{a.fill(0);k.fill(0)}
  }
  if(action==='favorite'||action==='recent'){
   const c=catalog().find(x=>x.id===p.packId),item=wire.stickerID(p.stickerId);
   if(c?!c.items.some(x=>x.id===item):!(await record(this,wire.packID(p.packId))).manifest.stickers.some(x=>x.id===item))throw Error('Стикер не найден');
   const key=action==='favorite'?'favorites':'recent',current=s[key].filter(x=>x.packId!==p.packId||x.stickerId!==item),was=current.length!==s[key].length;
   s[key]=(action==='favorite'&&was?current:[{packId:p.packId,stickerId:item},...current]).slice(0,100);await this.storage.write(indexName(this),s);return true
  }
  const pack=wire.packID(p.packId),r=await record(this,pack);
  if(action==='publish'){if(r.revision!==0)throw Error('Набор уже опубликован');await publish(this,r,0);await store(this,s,r);return view(r)}
  if(action==='edit'){
   if(r.role!=='owner'||!Array.isArray(p.keep)||!Array.isArray(p.add)||p.keep.length+p.add.length<1||p.keep.length+p.add.length>100)throw Error('Некорректный состав набора');
   const kept=p.keep.map(x=>{const m=r.manifest.stickers.find(s=>s.id===wire.stickerID(x));if(!m)throw Error('Стикер не найден');return m}),added=[];
   for(const sid of p.add)added.push(await localSticker(this,sid));
   r.manifest=wire.manifest({...r.manifest,stickers:[...kept,...added],revision:r.revision>0?wire.revision(r.revision+1):1});
   if(r.revision>0)await publish(this,r,r.revision);await store(this,s,r);return view(r)
  }
  if(action==='rename'){if(r.role!=='owner')throw Error('Изменять набор может только владелец');r.manifest.title=wire.label(p.title,true);if(r.revision>0){r.manifest.revision=wire.revision(r.revision+1);await publish(this,r,r.revision)}await store(this,s,r);return view(r)}
  if(action==='remove'){if(r.revision>0)await this.request('DELETE',path(pack,r.role==='owner'?'':'/save'));s.ids=s.ids.filter(x=>x!==pack);s.favorites=s.favorites.filter(x=>x.packId!==pack);s.recent=s.recent.filter(x=>x.packId!==pack);await this.storage.write(indexName(this),s);await this.storage.remove(fileName(this,pack));return true}
  throw Error('Неизвестная операция набора')
 });
}
module.exports={install,catalog};
