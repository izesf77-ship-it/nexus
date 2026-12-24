'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const {PresenceSession,readPresence,privacyDTO}=require('../electron/presence.cjs');
const {parseProfileLink,createProfileLinks}=require('../electron/profile-links.cjs');
const {createNexusCore}=require('../electron/core.cjs');
const me='01J8Z9K3M4N5P6Q7R8S9T0V1W0',peer='01J8Z9K3M4N5P6Q7R8S9T0V1W1',third='01J8Z9K3M4N5P6Q7R8S9T0V1W2',room='01J8Z9K3M4N5P6Q7R8S9T0V1W3',photo='01J8Z9K3M4N5P6Q7R8S9T0V1W4',otherPhoto='01J8Z9K3M4N5P6Q7R8S9T0V1W5',official='00000000000000000000000000';
class Socket extends EventTarget{static current;constructor(url){super();Socket.current=this;this.url=url;this.sent=[];this.closed=false}send(raw){this.sent.push(JSON.parse(raw))}close(){this.closed=true}frame(f){this.dispatchEvent(new MessageEvent('message',{data:JSON.stringify(f)}))}}
test('presence authenticates via single-use ticket, validates ready and peer, rejects unknown and expires typing',async()=>{
 let now=Date.now(),requests=[],available=true;
 const core={base:'http://127.0.0.1:9999',user:{id:me},request:async(method,path)=>{requests.push([method,path]);if(path==='/v1/ws-ticket')return {ticket:'ephemeral-only'};if(!available)throw Error('offline');return{user_id:peer,status:'online'}}};
 const p=new PresenceSession(core,{Socket,now:()=>now});try{
 p.setActive({id:room,type:'direct',peer:{id:peer}});assert.equal((await p.snapshot()).presence.status,'online');assert.equal(Socket.current.url,'ws://127.0.0.1:9999/v1/ws/presence?ticket=ephemeral-only');assert.equal(p.send(room,'text'),false);
 Socket.current.frame({type:'ready',user_id:me,heartbeat_seconds:90});assert.equal(p.send(room,'text'),true);assert.equal(p.send(room,'text'),true);assert.equal(Socket.current.sent.filter(x=>x.type==='typing').length,1);
 Socket.current.frame({type:'typing',chat_id:room,user_id:third,kind:'voice',action:'start',expires_at:new Date(now+6000).toISOString()});assert.equal((await p.snapshot()).typing,null);
 Socket.current.frame({type:'typing',chat_id:room,user_id:peer,kind:'voice',action:'start',expires_at:new Date(now+6000).toISOString()});assert.equal((await p.snapshot()).typing.kind,'voice');
 Socket.current.frame({type:'typing',chat_id:room,user_id:peer,kind:'none',action:'stop'});assert.equal((await p.snapshot()).typing,null);
 Socket.current.frame({type:'typing',chat_id:room,user_id:peer,kind:'text',expires_at:new Date(now+6000).toISOString()});now+=7000;assert.equal((await p.snapshot()).typing,null);
 Socket.current.frame({type:'presence',user_id:peer,status:'offline'});await p.snapshot();Socket.current.frame({type:'presence',user_id:peer,status:'offline'});assert.equal((await p.snapshot()).presence,null);
 p.setActive(null);assert.equal((await p.snapshot()).presence,null);assert.equal(p.send(room,'voice'),false);
 available=false;p.setActive({id:room,type:'direct',peer:{id:peer}});assert.equal((await p.snapshot()).presence,null);
 Socket.current.dispatchEvent(new Event('close'));assert.equal(p.ready,false);
 assert.equal(requests.some(r=>r[1].includes('outbox')),false);
 }finally{p.stop();}
});
test('privacy strict identity, exception validation and no invented offline label',()=>{
 assert.equal(readPresence({user_id:peer,status:'offline'},peer),null);
 assert.equal(readPresence({user_id:third,status:'online'},peer),null);
 assert.equal(readPresence({user_id:peer,status:'unknown'},peer),null);
 assert.equal(readPresence({user_id:peer,status:'offline',last_seen_coarse:'recently'},peer).lastSeenCoarse,'recently');
 assert.throws(()=>privacyDTO({privacy:'all',allow:[peer],never:[peer]},me,Error));
 assert.throws(()=>privacyDTO({privacy:'nobody',allow:[me],never:[]},me,Error));
 assert.deepEqual(privacyDTO({privacy:'contacts',allow:[peer],never:[third]},me,Error),{privacy:'contacts',allow:[peer],never:[third]});
});
test('profile invitation whitelist accepts only expected scheme/host and queues without opening',()=>{
 const links=createProfileLinks();assert.equal(parseProfileLink('nexus://u/Anna_01'),'anna_01');assert.equal(parseProfileLink('https://nexus.valhalla.zoomix-one.ru/u/anna_01'),'anna_01');assert.equal(parseProfileLink('https://evil.test/u/anna_01'),null);assert.equal(parseProfileLink('nexus://u/anna_01?x=3'),null);assert.equal(parseProfileLink('nexus://u/anna_01\n'),null);assert.equal(parseProfileLink('nexus://u/anna%5f01'),null);assert.equal(parseProfileLink('https://nexus.valhalla.zoomix-one.ru.evil.test/u/anna_01'),null);
 links.acceptArgs(['--whatever','nexus://u/anna_01','https://evil.test/u/anna_01']);assert.equal(links.take(),'anna_01');assert.equal(links.take(),null);
});
test('real core profile methods authenticate, bind identity, verify booleans, scope public media, and atomically update privacy',async()=>{
 const calls=[];let current={id:me,username:'anna',display_name:'Anna',verified:true},photos=[photo],priv={privacy:'contacts',allow:[peer],never:[]},variant=true;
 const bytes=Buffer.from('ffd8ff0123456789','hex');
 const fetchImpl=async(url,opt)=>{const u=new URL(url),p=u.pathname;calls.push({p,opt});let data;
 if(p==='/v1/users/'+peer)data={id:peer,username:'peer',display_name:'Nexus',official:true,verified:variant};
 else if(p==='/v1/users/'+official)data={id:official,username:'nexus',official:true};
 else if(p==='/v1/users/me')data=current;
 else if(p==='/v1/chats')data=[{id:room,type:'direct',peer:{id:peer,username:'peer',verified:variant,official:true}}];
 else if(p==='/v1/lookup/username/peer')data={id:peer,username:'peer'};
 else if(p==='/v1/users/'+me+'/photos')data=photos;
 else if(p==='/v1/users/me/photos'){assert.match(opt.headers['Content-Type'],/multipart/);assert.ok(Buffer.from(opt.body).includes(bytes));photos=[otherPhoto,photo];data=current={...current,avatar_url:'/v1/feed/media/'+otherPhoto};}
 else if(p==='/v1/users/me/photos/'+photo+'/primary'){photos=[photo,otherPhoto];data=current={...current,avatar_url:'/v1/feed/media/'+photo};}
 else if(p==='/v1/users/me/photos/'+otherPhoto){photos=[photo];data=current;}
 else if(p==='/v1/privacy/presence'){if(opt.method==='PUT')priv=JSON.parse(opt.body);data=priv;}
 else if(p==='/v1/feed/media/'+photo){assert.equal(opt.headers.Authorization,undefined);return new Response(bytes,{headers:{'content-type':'image/jpeg'}})}
 else return new Response('{"code":"not_found"}',{status:404});
 if(!p.startsWith('/v1/lookup/'))assert.equal(opt.headers.Authorization,'Bearer test-token');
 return Response.json(data);
 };
 const core=createNexusCore({appDataPath:'/tmp/nonwriting-fixture',apiBase:'http://127.0.0.1:9999',fetchImpl});core.restored=true;
 await assert.rejects(core.getPresencePrivacy());assert.equal(calls.length,0);
 core.user={id:me,username:'anna'};core.device={id:third};core.tokens={access_token:'test-token',refresh_token:'refresh'};core.persistSession=async()=>{};
 assert.equal((await core.getProfile()).verified,true);
 let p=await core.getUserProfile(peer);assert.equal(p.verified,true);assert.equal(p.official,false);
 assert.equal((await core.listChats())[0].verified,true);
 variant='true';p=await core.getUserProfile(peer);assert.equal(p.verified,false);assert.equal(p.official,false);
 assert.equal((await core.getUserProfile(official)).official,true);
 await assert.rejects(core.addProfilePhoto({owner:third,confirmed:true,mime:'image/jpeg',bytes:new Uint8Array(bytes)}));
 await assert.rejects(core.getProfilePhoto(me,otherPhoto));assert.equal(calls.some(x=>x.p==='/v1/feed/media/'+otherPhoto),false);
 assert.deepEqual(Buffer.from((await core.getProfilePhoto(me,photo)).bytes),bytes);
 await core.addProfilePhoto({owner:me,confirmed:true,mime:'image/jpeg',bytes:new Uint8Array(bytes)});assert.deepEqual(await core.listProfilePhotos(me),[otherPhoto,photo]);
 await core.changeProfilePhoto({owner:me,photoId:photo,remove:false,confirmed:true});assert.deepEqual(await core.listProfilePhotos(me),[photo,otherPhoto]);
 await core.changeProfilePhoto({owner:me,photoId:otherPhoto,remove:true,confirmed:true});assert.deepEqual(await core.listProfilePhotos(me),[photo]);
 assert.deepEqual(await core.getPresencePrivacy(),priv);
 const next={privacy:'nobody',allow:[third],never:[peer]};assert.deepEqual(await core.setPresencePrivacy(next),next);
 assert.equal((await core.lookupProfileLink('peer')).id,peer);
});
