'use strict';
require('./no-platform-chacha.cjs')();
const test=require('node:test'),assert=require('node:assert/strict'),crypto=require('node:crypto');
const wire=require('../electron/sticker-pack-crypto.cjs'),{validateLink,hasLink}=require('../electron/message-links.cjs');
const owner='01J8Z9K3M4N5P6Q7R8S9T0V1W2',peer='01J8Z9K3M4N5P6Q7R8S9T0V1W3',chat='01J8Z9K3M4N5P6Q7R8S9T0V1W4',mid='01J8Z9K3M4N5P6Q7R8S9T0V1W5',sid='c961ff6f-728a-4f07-862a-474762a902b4';
const png=Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLttAAAAABJRU5ErkJggg==','base64'),seed=Buffer.alloc(32,42),key=Buffer.alloc(32,66),nonce=Buffer.alloc(12,7);
const manifest={v:1,id:'pack-1234abcd',title:'Набор',author:'Тест',authorID:owner,revision:1,stickers:[{id:sid,mime:'image/png',data:png.toString('base64')}],shareToken:'0123456789abcdef0123456789abcdef'};
test('exact iOS bundle AES-GCM double nonce and account-key ChaCha/HKDF are authenticated and bounded',()=>{
 const bundle=wire.sealManifest(manifest,key,nonce);assert.deepEqual(bundle.subarray(0,24),Buffer.concat([nonce,nonce]));
 const d=crypto.createDecipheriv('aes-256-gcm',key,nonce);d.setAAD(Buffer.from('nexus-sticker-bundle-v1|'+manifest.id));d.setAuthTag(bundle.subarray(-16));assert.equal(JSON.parse(Buffer.concat([d.update(bundle.subarray(24,-16)),d.final()])).title,manifest.title);
 assert.deepEqual(wire.openManifest(bundle,key,manifest.id),wire.manifest(manifest));assert.throws(()=>wire.openManifest(bundle,key,'other-pack'));assert.throws(()=>wire.openManifest(bundle,Buffer.alloc(32),manifest.id));
 const altered=Buffer.from(bundle);altered[altered.length-1]^=1;assert.throws(()=>wire.openManifest(altered,key,manifest.id));assert.throws(()=>wire.sealManifest({...manifest,stickers:[manifest.stickers[0],manifest.stickers[0]]},key));
 const a=wire.accountSyncKey(seed,owner);assert.deepEqual(a,Buffer.from(crypto.hkdfSync('sha256',seed,Buffer.from('nexus-sticker-sync-v1'),Buffer.from('nexus.saved-packs.v1|'+owner),32)));
 const wrap=wire.wrapPackKey(key,a,owner,manifest.id,nonce);assert.equal(wrap.length,60);assert.deepEqual(wire.unwrapPackKey(wrap,a,owner,manifest.id),key);assert.throws(()=>wire.unwrapPackKey(wrap,a,peer,manifest.id));
 // Independent Python cryptography HKDF/ChaCha20Poly1305 vector.
 assert.equal(a.toString('hex'),'706b82a51798646642a04976e0dc3685289b9d1da5834dbed6a1f57b584598b3');
 assert.equal(wrap.toString('hex'),'070707070707070707070707391bd29f5bc50e3c7254f12eac6100aa324ae2495dc0e40076fd53e035bd35af7a2719d71bae73feb4834db2296154b8');
 assert.throws(()=>wire.unwrapPackKey(wrap,a,owner,'pack-5678abcd'));
 const badWrap=Buffer.from(wrap);badWrap[15]^=1;assert.throws(()=>wire.unwrapPackKey(badWrap,a,owner,manifest.id));
 assert.throws(()=>wire.unwrapPackKey(wrap.subarray(0,-1),a,owner,manifest.id));
 const ref=wire.ref({v:1,id:manifest.id,title:manifest.title,authorID:owner,revision:1,builtIn:false,stickerIDs:[sid],key:key.toString('base64'),token:manifest.shareToken});
 assert.ok(ref);assert.equal(wire.ref({...ref,key:undefined}),undefined);assert.equal(wire.refView(ref).key,undefined);assert.equal(wire.refView(ref).token,undefined);assert.equal(wire.refView(ref).available,true)
});
test('external links require ordinary HTTP(S), do not accept credentials or executable schemes',()=>{
 assert.equal(validateLink('https://example.com/a'),'https://example.com/a');assert.ok(hasLink('Привет [пример](https://example.com/a)'));assert.ok(!hasLink('javascript:alert(1)'));
 for(const x of ['file:///tmp/x','javascript:alert(1)','data:text/html,x','https://name:secret@example.com','https://example.com/\n'])assert.throws(()=>validateLink(x))
});
test('new media filters and links only disclose authenticated local chat rows and never pass keys',async()=>{
 class C{constructor(){this.user={id:owner};this.ready=true;this.cache={groups:{[chat]:{items:[...['photo','video_note','voice','audio','document','sticker'].map((kind,i)=>({id:String(i),chatId:chat,status:'sent',seq:i+1,_media:{kind,key:'secret'}})),{id:'link',chatId:chat,status:'sent',seq:8,text:'https://example.com'},{id:'wrong',chatId:peer,status:'sent',seq:9,text:'https://another.example'},{id:'unconfirmed',chatId:chat,status:'encrypted',seq:10,text:'https://invalid.example'}]}}}}serial(f){return f()}async restore(){}async lookupChat(){return{id:chat,type:'direct'}}async sync(){}}
 require('../electron/profile-gallery.cjs').install(C,{id:x=>x,fault:x=>Error(x),publicMessage:i=>({id:i.id,seq:i.seq,text:i.text,media:i._media?{kind:i._media.kind}:undefined})});
 const c=new C;for(const [f,k] of [['voice','voice'],['audio','audio'],['video_note','video_note']]){const r=await c.listSharedMedia(chat,{filter:f});assert.equal(r.items.length,1);assert.equal(r.items[0].media.kind,k);assert.equal(r.items[0].media.key,undefined)}
 assert.deepEqual((await c.listSharedMedia(chat,{filter:'links'})).items.map(x=>x.id),['link']);const overview=await c.listSharedMedia(chat,{filter:'overview'});assert.equal(overview.items.length,6);assert.ok(overview.items.every(i=>i.media?.kind!=='sticker'));assert.deepEqual((await c.listSharedMedia(chat,{filter:'documents'})).items.map(i=>i.media.kind),['document']);assert.equal((await c.listSharedMedia(chat,{filter:'video_only'})).items.length,0);c.cache.groups[chat].blocked=true;await assert.rejects(c.listSharedMedia(chat,{filter:'links'}))
});
test('authenticated encrypted pack create/publish/save/sync fixture; raw server receives ciphertext and wraps only',async()=>{
 const server=new Map(),storage=new Map(),users=[owner,peer],calls=[];
 function storageFor(records=storage){return{async load(k){return records.has(k)?structuredClone(records.get(k)):null},async write(k,v){records.set(k,structuredClone(v))},async remove(k){records.delete(k)}}}
 class C{constructor(user,records=storage){this.user={id:user,username:'test',displayName:'Тест'};this.base='http://localhost';this.tokens={access_token:user};this.device={id:'fixture'};this.storage=storageFor(records);this.cache={groups:{}}}serial(f){return f()}async restore(){}async lookupChat(){return{id:chat,type:'direct'}}async sync(){}async request(method,p,b){calls.push([this.user.id,method,p]);if(p==='/v1/sticker-packs/saved'){return{packs:[...server.entries()].filter(([id,r])=>r.wraps.has(this.user.id)).map(([id,r])=>({pack_id:id,owner_id:r.owner,role:r.owner===this.user.id?'owner':'saved',revision:r.revision,available:true,key_wrap:r.wraps.get(this.user.id)}))}}const id=p.split('/')[3],r=server.get(id);if(method==='POST'&&p.endsWith('/save')){assert.equal(crypto.createHash('sha256').update(b.token).digest('base64'),r.tokenHash);r.wraps.set(this.user.id,b.key_wrap);return{pack_id:id,owner_id:r.owner,role:'saved',revision:r.revision}}if(method==='DELETE'){server.delete(id);return null}throw Error('wrong route: '+p)}
 async fetch(u,o){const p=new URL(u).pathname,id=p.split('/')[3];calls.push([this.user.id,o.method,p]);assert.equal(o.redirect,'error');if(o.method==='PUT'){const old=server.get(id),revision=(old?.revision||0)+1;assert.equal(Number(o.headers['X-Nexus-Pack-Expected-Revision']),revision-1);assert.ok(!o.body.includes(Buffer.from('Мой набор')));assert.ok(!o.body.includes(png));const digest=crypto.createHash('sha256').update(o.body).digest('base64');server.set(id,{owner:this.user.id,revision,body:Buffer.from(o.body),tokenHash:o.headers['X-Nexus-Pack-Token-Hash'],wraps:new Map([...(old?.wraps||[]),[this.user.id,o.headers['X-Nexus-Pack-Key-Wrap']]])});return new Response(JSON.stringify({pack_id:id,revision,bundle_sha256:digest}),{status:200})}
 const r=server.get(id);assert.ok(r.wraps.has(this.user.id)||crypto.createHash('sha256').update(o.headers['X-Nexus-Pack-Token']).digest('base64')===r.tokenHash);return new Response(r.body,{headers:{'X-Nexus-Pack-Revision':String(r.revision),'X-Nexus-Pack-Owner':r.owner,'X-Content-SHA256':crypto.createHash('sha256').update(r.body).digest('base64')}})
 }
 }
 require('../electron/sticker-packs.cjs').install(C,{id:x=>x,fault:x=>Error(x)});
 const sender=new C(owner),receiver=new C(peer);await sender.rememberStickerPackSyncKey(seed,owner);await receiver.rememberStickerPackSyncKey(Buffer.alloc(32,99),peer);
 await sender.storage.write('stickers-'+owner+'.bin',[{id:sid,mime:'image/png',size:png.length}]);await sender.storage.write('sticker-'+owner+'-'+sid+'.bin',{bytes:png.toString('base64')});
 const initial=await sender.listStickerPacks();assert.deepEqual(initial.packs.map(p=>p.id),['builtin-emotions','builtin-reactions','builtin-animals','builtin-food']);
 const created=await sender.stickerPackAction('create',{title:'Мой набор',stickers:[sid]});assert.equal(created.revision,0);assert.equal(server.size,0);
 const published=await sender.stickerPackAction('publish',{packId:created.id});assert.equal(published.revision,1);assert.equal(published.key,undefined);
 const ref=await sender.stickerReferenceForSend({packId:created.id,stickerId:sid},png,'image/png');assert.ok(ref.key&&ref.token);assert.equal(wire.refView(ref).token,undefined);
 // Model cache entry produced by authenticated MLS receive, no raw renderer capability accepted.
 receiver.cache.groups[chat]={items:[{id:mid,chatId:chat,status:'sent',_stickerPack:ref}]};
 await receiver.stickerPackAction('saveMessagePack',{chatId:chat,messageId:mid});const received=(await receiver.listStickerPacks()).packs.find(p=>p.id===created.id);assert.equal(received.title,'Мой набор');assert.equal(received.key,undefined);assert.deepEqual(Buffer.from((await receiver.getStickerPackItem(created.id,sid)).bytes),png);
 await receiver.stickerPackAction('favorite',{packId:created.id,stickerId:sid});assert.equal((await receiver.listStickerPacks()).favorites.length,1);
 const newDevice=new C(peer,new Map());await newDevice.rememberStickerPackSyncKey(Buffer.alloc(32,99),peer);await newDevice.stickerPackAction('sync');assert.equal((await newDevice.listStickerPacks()).packs.find(p=>p.id===created.id).title,'Мой набор');await sender.stickerPackAction('rename',{packId:created.id,title:'Новое имя'});await newDevice.stickerPackAction('sync');assert.equal((await newDevice.listStickerPacks()).packs.find(p=>p.id===created.id).revision,2);await sender.stickerPackAction('edit',{packId:created.id,keep:[sid],add:[]});await newDevice.stickerPackAction('sync');assert.equal((await newDevice.listStickerPacks()).packs.find(p=>p.id===created.id).revision,3);await receiver.stickerPackAction('sync');assert.ok(calls.some(x=>x[2]==='/v1/sticker-packs/saved'));
 await assert.rejects(receiver.stickerPackAction('rename',{packId:created.id,title:'Чужой'}));await assert.rejects(sender.stickerReferenceForSend({packId:created.id,stickerId:sid},Buffer.from('wrong'),'image/png'));
});
test('forward pack requires explicit opt-in and confirmed same-source media, never trusts renderer credentials or unpublished refs',async()=>{
 const media=require('../electron/media.cjs'),{install}=require('../electron/conversation.cjs'),target='01J8Z9K3M4N5P6Q7R8S9T0V1W6',attachment='01J8Z9K3M4N5P6Q7R8S9T0V1W7';
 const original=media.encodeNXMF(png,'source-file'),wireMedia={id:'source-file',attachment,kind:'sticker',name:'sticker.png',mime:'image/png',size:original.size,key:original.key.toString('base64'),nonce:original.prefix.toString('base64'),sha256:original.sha256.toString('base64')};
 const ref=wire.ref({v:1,id:manifest.id,title:manifest.title,authorID:owner,revision:1,builtIn:false,stickerIDs:[sid],key:key.toString('base64'),token:manifest.shareToken});
 const baseRow={type:'mls_application',chat_id:chat,message_id:mid,chat_seq:1,sender_id:owner,sender_device_id:owner,client_msg_id:'fixture-transfer',payload:{ciphertext_hex:'010203'}};
 class C{
  constructor(){this.user={id:owner};this.cache={groups:{[chat]:{items:[{id:mid,chatId:chat,seq:1,senderId:owner,senderDeviceId:owner,clientMsgId:'fixture-transfer',_cipherTag:require('../electron/message-binding.cjs').cipherTag('010203'),status:'sent',text:'Sticker fixture',_media:wireMedia,_stickerPack:ref}]},[target]:{items:[]}}};this.allowed=new Set([chat,target]);this.sent=[];this.row=structuredClone(baseRow)}
  serial(fn){return fn()}async restore(){}async lookupChat(id){if(!this.allowed.has(id))throw Error('Недоступен');return{id,title:'fixture',type:'direct'}}async sync(){}async request(method,url){assert.equal(method,'GET');assert.equal(url,'/v1/chats/'+chat+'/messages?before_seq=2&limit=1');return{messages:[this.row]}}async requestBytes(method,url){assert.equal(method,'GET');assert.equal(url,'/v1/attachments/'+attachment);return Buffer.from(original.cipher)}
  async sendAttachmentInternal(cid,x,pack){assert.equal(cid,target);assert.deepEqual(x.bytes,png);assert.equal(x.key,undefined);assert.equal(x.attachment,undefined);this.sent.push(pack);return {id:mid,chatId:cid,status:'sent',stickerPack:wire.refView(pack)}}
 }
 install(C,{id:wire.ownerID,fault:Error,media});
 const c=new C(),args={sourceChatId:chat,targetChatId:target,messageId:mid};let sent=await c.forwardMessage({...args,stickerPack:ref});assert.equal(sent.stickerPack,undefined);assert.equal(c.sent.at(-1),undefined);
 sent=await c.forwardMessage({...args,includeStickerPack:true,stickerPack:{...ref,token:'fake-token-should-not-be-used'}});assert.deepEqual(c.sent.at(-1),ref);assert.equal(sent.stickerPack.key,undefined);assert.equal(sent.stickerPack.token,undefined);
 const row=c.cache.groups[chat].items[0];for(const bad of [undefined,{...ref,key:undefined},{...ref,key:undefined,token:undefined},{...ref,token:'x'},{v:1,id:'builtin-unknown',title:'Unknown',revision:1,builtIn:true,stickerIDs:['unknown-x']}]){row._stickerPack=bad;sent=await c.forwardMessage({...args,includeStickerPack:true});assert.equal(sent.stickerPack,undefined)}
 row._stickerPack=ref;const count=c.sent.length;c.row.payload.ciphertext_hex='010204';await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}),/изменилось/);assert.equal(c.sent.length,count);c.row=structuredClone(baseRow);const savedTag=row._cipherTag;delete row._cipherTag;await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}));row._cipherTag=savedTag;row.chatId=target;await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}));row.chatId=chat;
 c.allowed.delete(target);await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}));c.allowed.add(target);row.status='encrypted';await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}));
 row.status='sent';row.deletedAt='2026-01-01';await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}));delete row.deletedAt;c.cache.groups[chat].dirty=true;await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}));
 c.cache.groups[chat].dirty=false;c.user=null;await assert.rejects(c.forwardMessage({...args,includeStickerPack:true}));
});

test('public catalog validates offline previews, rejects tampering and syncs opaque state',async()=>{
 const api=require('../electron/public-stickers.cjs'),{sha}=require('../electron/sticker-format.cjs');
 const valid=Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII=','base64');
 const digest=sha(valid),item={id:'nx-'+digest.slice(0,32),format:'png',width:1,height:1,sha256:digest,preview:digest,emoji:['👋'],keywords:['привет'],packId:'builtin-public-hello'};
 const pack={id:item.packId,version:1,author:'Fixture',attribution:'Test',license:'Test',source:'Local',licenseUrl:'',description:'',category:'Test',title:'Привет',cover:item.id,count:1,stickers:[item]};
 const doc={version:1,packs:[pack]};
 assert.throws(()=>api.validate({version:1,packs:[pack,pack]}));
 let remote={revision:0,blob:''},fetches=0;
 const data=new Map(),storage={load:async k=>data.get(k),write:async(k,v)=>data.set(k,v)};
 const c={user:{id:owner},storage,base:'https://example.test',fetch:async(url,params)=>{
  fetches++;assert.equal(params.credentials,'omit');assert.equal(params.headers,undefined);
  return Response.json({data:valid.toString('base64')})
 },request:async(method,path,body)=>{
  assert.equal(path,'/v1/stickers/library');
  if(method==='PUT'){assert.equal(body.revision,remote.revision);remote={...body,revision:body.revision+1}}
  return remote;
 }};
 const accountKey=async()=>wire.accountSyncKey(seed,owner);
 await api.library(c,accountKey,v=>{v.installed.push(item.packId);v.favorites.push(item.id)});
 assert.ok(!Buffer.from(remote.blob,'base64').includes(item.id));
 assert.deepEqual((await api.library(c,accountKey)).favorites,[item.id]);
 await assert.rejects(api.library(c,async()=>Buffer.alloc(32,77)));
 assert.equal(await api.asset(c,item,true,true),null);
 assert.deepEqual(Buffer.from(await api.asset(c,item,true,false)),valid);
 assert.deepEqual(Buffer.from(await api.asset(c,item,true,true)),valid);assert.equal(fetches,1);
 data.set('catalog-example.bin',doc);
 const sel={stickerId:item.id,packId:item.packId};
 const ref=await api.reference(c,'example',sel,valid,'image/png');
 assert.equal(wire.refView(ref).publicItem,item.id);
 await assert.rejects(api.reference(c,'example',sel,png,'image/png'));
 data.set('public-'+digest+'.bin',{data:png.toString('base64')});
 await assert.rejects(api.asset(c,item,true,true));
});
