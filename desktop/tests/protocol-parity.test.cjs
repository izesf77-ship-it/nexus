'use strict';
require('./no-platform-chacha.cjs')();
const {test}=require('node:test');
const assert=require('node:assert/strict');
const crypto=require('node:crypto'),fs=require('node:fs/promises'),os=require('node:os'),path=require('node:path');
const {createNexusCore,sidecar}=require('../electron/core.cjs');
const {resetFacts}=require('../electron/direct-rekey.cjs');
const realBin=process.env.NEXUS_CRYPTO_TEST_BINARY;
const saved=require('../electron/saved-history.cjs');
const control=require('../electron/call-control.cjs');
const me='01J8Z9K3M4N5P6Q7R8S9T0V1W2',peer='01J8Z9K3M4N5P6Q7R8S9T0V1W3',chat='01J8Z9K3M4N5P6Q7R8S9T0V1W4',peerDevice='01J8Z9K3M4N5P6Q7R8S9T0V1W5',notes='01J8Z9K3M4N5P6Q7R8S9T0V1W6',callId='01J8Z9K3M4N5P6Q7R8S9T0V1W7',otherDevice='01J8Z9K3M4N5P6Q7R8S9T0V1W8';
const seed=Buffer.from([...Array(32).keys()].map(n=>n+0x60)),recovery='AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT';
const escrow={version:1,kdf:'hkdf-sha256',cipher:'chacha20poly1305',kdf_salt:Buffer.from([...Array(32).keys()].map(n=>n+0x20)).toString('base64'),nonce:Buffer.from([...Array(12).keys()].map(n=>n+0x40)).toString('base64'),fingerprint:'aIlNWPGPLDTUnrL0sRDgQs0PMVCk3DkkPX9jvVmMB4M=',ciphertext:'0mcsIdIW26VleHIhMr9Pubm1W6LnVs5Lz6FOZZBj4ZmDchTHg783bdgu6ouUvC8uQM4iiLSTFkoXKzW4aYu4df2U/e8YBa8xlCrhJ5dXX1YQCg=='};
const user={id:me,username:'anna',display_name:'Anna'},tokens={access_token:'access-test',refresh_token:'refresh-test'};
const stamp='2026-12-24T11:00:00Z';
function fixtureStore(){const key=crypto.randomBytes(32);return {isEncryptionAvailable:()=>true,getSelectedStorageBackend:()=>'fixture',encryptString(text){const iv=crypto.randomBytes(12),c=crypto.createCipheriv('aes-256-gcm',key,iv);return Buffer.concat([iv,c.update(text),c.final(),c.getAuthTag()]);},decryptString(b){const d=crypto.createDecipheriv('aes-256-gcm',key,b.subarray(0,12));d.setAuthTag(b.subarray(-16));return Buffer.concat([d.update(b.subarray(12,-16)),d.final()]).toString();}};}
async function fixture(t,{realBinary,loseReset=false}={}){
 const dir=await fs.mkdtemp(path.join(os.tmpdir(),'nx-parity-'));t.after(()=>fs.rm(dir,{recursive:true,force:true}));
 const requests=[],ops=[],events=[],noteRows=[],chatRows=[];let device,acked=0,group=[],createdBy=me,malformedRoster=false,replyPlain=Buffer.from(JSON.stringify({v:2,text:'fixture message'}));
 const real=realBinary?sidecar(realBinary):null,peerKey=crypto.randomBytes(32).toString('hex');
 let fixtureReceipt=null,attempts=0,invalidDirectRoster=false;const peerOp=(op,data,sender,roster)=>real({op,identity:peerDevice,state:path.join(dir,'peer-mls.bin'),key:peerKey,group:chat,...(data?{data}:{}),...(sender?{sender}:{}),...(roster?{roster}:{})});
 let peerKp=Buffer.alloc(64,1);if(real){await peerOp('initialize');peerKp=Buffer.from((await peerOp('keyPackage')).data,'hex');}
 const note=()=>({id:notes,saved:true,type:'group',title:'Избранное',created_by:me,member_count:1,my_role:'owner',last_seq:noteRows.length});
 const direct=()=>({id:chat,created_by:createdBy,type:'direct',peer:{id:peer,display_name:'Peer'},last_seq:chatRows.length});
 const fetchImpl=async(url,opt)=>{
  const u=new URL(url),q=u.pathname,m=opt.method,body=opt.body?JSON.parse(opt.body):undefined;requests.push({q,m,body});
  let out;
  if(q==='/v1/recovery/fetch')out={account_id:me,ticket:'fixture',escrow};
  else if(q==='/v1/lookup/username/anna'||q==='/v1/users/me')out=user;
  else if(q==='/v1/auth/login'){device=body.device.device_id;out={user,device:{id:device},tokens};}
  else if(q==='/v1/auth/refresh')out=tokens;
  else if(q==='/v1/auth/logout')out={status:'ok'};
  else if(q.endsWith('/keypackages'))out={available:1};
  else if(q==='/v1/chats/saved'){assert.equal(m,'POST');out=note();}
  else if(q==='/v1/chats')out=[note(),direct()];
  else if(q===`/v1/chats/${notes}/members`)out={data:[{user_id:me,device_ids:[device,otherDevice]},...(malformedRoster?[{user_id:peer,device_ids:[peerDevice]}]:[])]};
  else if(q===`/v1/chats/${chat}/members`)out={data:[{user_id:me,device_ids:[device]},{user_id:peer,device_ids:[peerDevice,...(invalidDirectRoster?[device]:[])]}]};
  else if(q===`/v1/users/${peer}/keypackage`)out={device_id:peerDevice,key_package:peerKp.toString('base64')};
  else if(q===`/v1/chats/${notes}/messages`||q===`/v1/chats/${chat}/messages`){
   const rows=q.includes(notes)?noteRows:chatRows,cid=q.includes(notes)?notes:chat;
   if(m==='GET'){const before=Number(u.searchParams.get('before_seq')??Infinity),limit=Number(u.searchParams.get('limit')??200);const filtered=rows.filter(r=>r.chat_seq<before);out={messages:filtered.slice(-limit).reverse(),has_more:filtered.length>limit};}
   else{let row=rows.find(r=>r.client_msg_id===body.client_msg_id);if(!row){row={chat_id:cid,chat_seq:rows.length+1,message_id:String(rows.length+1).padStart(26,'0'),sender_id:me,sender_device_id:device,created_at:stamp,...body};rows.push(row);}out={message_id:row.message_id,chat_seq:row.chat_seq,created_at:row.created_at};}
  }else if(q.startsWith(`/v1/chats/${notes}/messages/`)&&m==='PATCH'){const row=noteRows.find(r=>r.message_id===q.split('/').at(-1));Object.assign(row,{payload:body.payload,edited_at:stamp});out=row;}
  else if(q==='/v1/sync')out={events:events.filter(e=>e.seq>Number(u.searchParams.get('since_seq'))),head_seq:events.length};
  else if(q==='/v1/sync/ack'){acked=body.seq;out={status:'ok'};}
  else throw Error('unexpected fixture route '+q);
  return new Response(JSON.stringify(out),{status:200,headers:{'Content-Type':'application/json'}});
 };
 const cryptoAdapter=async q=>{ops.push(q.op);if(real){
  const r=await real(q);if(q.op==='replaceDirect'){attempts++;fixtureReceipt=r;if(loseReset){loseReset=false;throw Object.assign(Error('lost native reset response'),{code:'network'});}}return r;
 }switch(q.op){case'initialize':return {ready:true};case'groupInfo':return {exists:group.length>0,epoch:1,members:[...group]};case'createGroup':group=[device];return {epoch:0};case'addMember':group=[device,peerDevice];return {commit:'abcd',welcome:'efab'};case'encrypt':return {data:'a1b2c3d4'};case'process':return {kind:'application',data:replyPlain.toString('hex')};case'replaceDirect':{
  attempts++;const f=resetFacts(direct(),chatRows.find(r=>r.message_id===q.event)).facts;
  if(f.seq!==q.seq||f.sender!==q.sender)throw Error('wrong native reset request');
  if(fixtureReceipt){if(fixtureReceipt.seq!==f.seq||fixtureReceipt.digest!==f.digest)throw Error('receipt mismatch');return {...fixtureReceipt,duplicate:true};}
  fixtureReceipt={seq:f.seq,event:f.event,sender:f.sender,digest:f.digest,epoch:1,duplicate:false};group=[device,peerDevice];
  if(loseReset){loseReset=false;throw Object.assign(Error('lost native reset response'),{code:'network'});}return fixtureReceipt;
 }default:throw Error(q.op);}};
 const options={appDataPath:dir,safeStorage:fixtureStore(),apiBase:'http://127.0.0.1:12345',cryptoAdapter,fetchImpl};
 const core=createNexusCore(options);await core.signIn({username:'anna',recoveryKey:recovery});
 function addPeer(){const row={chat_id:chat,chat_seq:chatRows.length+1,message_id:String(chatRows.length+1).padStart(26,'0'),sender_id:peer,sender_device_id:peerDevice,created_at:stamp,type:'mls_application',payload:{ciphertext_hex:'010203'}};chatRows.push(row);return row;}
 function queue(type,payload,cid=chat){events.push({seq:events.length+1,type,chat_id:cid,payload});}
 return {core,options,dir,requests,ops,noteRows,chatRows,queue,addPeer,setCreator:v=>createdBy=v,setRoster:v=>malformedRoster=v,setDirectRoster:v=>invalidDirectRoster=v,setPlain:v=>replyPlain=v,acked:()=>acked,device:()=>device,attempts:()=>attempts,receipt:()=>fixtureReceipt,peerOp,
  async freshPeer(){if(!real)throw Error('real fixture required');const key=crypto.randomBytes(32).toString('hex'),op=(op,data,sender)=>real({op,identity:peerDevice,state:path.join(dir,'peer-reinstalled-mls.bin'),key,group:chat,...(data?{data}:{}),...(sender?{sender}:{})});await op('initialize');await op('createGroup');const kp=await core.command('keyPackage');const reset=await op('addMember',kp.data);return {op,reset};}
 };
}
function wire(){const h=Buffer.alloc(18);h.write('NXEK');h[4]=1;h[5]=1;h.writeBigUInt64BE(1n,6);h.writeUInt16BE(26,14);h.writeUInt16BE(26,16);return Buffer.concat([h,Buffer.from(chat+callId),Buffer.alloc(96,0x7f)]);}
function invite(){return {call_id:callId,chat_id:chat,initiator_id:peer,actor_id:peer,kind:'audio',status:'ringing',state:'ringing',started_at:stamp,ring_expires_at:'2026-12-24T11:00:30Z',peer:{id:peer,display_name:'Server Peer'}};}
test('SavedHistory NXSV01 independent fixed vector and account/chat/tamper rejection',()=>{
 const root=saved.rootFor(seed,me),nonce=Buffer.from('00112233445566778899aabb','hex'),plain=Buffer.from('notes from iOS');
 const w=saved.seal(root,me,notes,plain,nonce);
 assert.equal(root.toString('hex'),'4bfffd1c85940a88f897af3df89d195aabb30bd0ad8a759dde3706e4c50e6a4d');
 assert.equal(w.toString('hex'),'4e585356303100112233445566778899aabb6e94284f5347ab3d0807ea4a9cee12b7a350eaab1bd8dfd0e92bb8c6068f');
 assert.deepEqual(saved.open(root,me,notes,me,w),plain);assert.equal(saved.open(root,me,chat,me,w),null);assert.equal(saved.open(root,me,notes,peer,w),null);w[w.length-1]^=1;assert.equal(saved.open(root,me,notes,me,w),null);
});
test('real core Saved route, encrypted notes, edit, restart, other owner device, bounded roster',async t=>{
 const f=await fixture(t);assert.equal((await f.core.savedMessages()).kind,'saved');assert.equal((await f.core.listChats())[0].kind,'saved');
 const first=await f.core.sendMessage(notes,'private owner note');
 assert.equal(first.text,'private owner note');assert.equal(f.noteRows.length,1);assert.ok(f.noteRows[0].payload.ciphertext_hex.startsWith('4e5853563031'));assert.ok(!f.ops.includes('encrypt'));
 assert.equal((await f.core.editMessage(notes,first.id,'edited owner note')).text,'edited owner note');
 const otherPayload=saved.seal(saved.rootFor(seed,me),me,notes,Buffer.from(JSON.stringify({v:2,text:'other device note'})));
 f.noteRows.push({chat_id:notes,chat_seq:2,message_id:'00000000000000000000000002',sender_id:me,sender_device_id:otherDevice,created_at:stamp,type:'mls_application',payload:{ciphertext_hex:otherPayload.toString('hex')}});
 const c=createNexusCore(f.options);assert.equal((await c.status()).authenticated,true);assert.deepEqual((await c.messages(notes)).map(m=>m.text),['edited owner note','other device note']);
 assert.ok(!JSON.stringify(f.requests).includes('private owner note'));assert.ok(!JSON.stringify(f.requests).includes('edited owner note'));
 for(const n of await fs.readdir(path.join(f.dir,'nexus-secure-v1'))){const bytes=await fs.readFile(path.join(f.dir,'nexus-secure-v1',n));assert.ok(!bytes.includes(seed));assert.ok(!bytes.includes(Buffer.from('other device note')));}
 f.setRoster(true);await assert.rejects(c.sendMessage(notes,'must not send'),/состав Избранного/);assert.equal(f.noteRows.length,2);
});
test('SavedHistory rejects duplicate sequence, changed sender/device binding and old sessions without root',async t=>{
 const f=await fixture(t);const first=await f.core.sendMessage(notes,'note');const old={...f.noteRows[0]};
 f.noteRows.push({...old,message_id:'00000000000000000000000002'});await assert.rejects(f.core.messages(notes),/история|номер/);f.noteRows.pop();
 f.noteRows[0].sender_device_id=otherDevice;await assert.rejects(f.core.messages(notes),/привязка/);Object.assign(f.noteRows[0],old);
 const session=await f.core.storage.load('session.bin');delete session.savedRoot;await f.core.storage.write('session.bin',session);
 const c=createNexusCore(f.options);assert.equal((await c.status()).authenticated,true);assert.equal((await c.listChats())[0].canSend,false);await assert.rejects(c.sendMessage(notes,'old session must recover again'));
});
test('non-creator never attempts initial MLS group creation or keypackage consumption',async t=>{
 const f=await fixture(t);f.setCreator(peer);assert.equal((await f.core.listChats()).find(c=>c.id===chat).canSend,false);
 await assert.rejects(f.core.sendMessage(chat,'must wait'),e=>e.code==='group_bootstrap_pending');assert.equal(f.chatRows.length,0);assert.ok(!f.ops.includes('createGroup'));assert.ok(!f.requests.some(r=>r.q.endsWith('/keypackage')));
});
test('known validated call event ACK; unknown or malformed event remains unacknowledged',async t=>{
 const f=await fixture(t),seen=[];f.core.onCallEvent=e=>seen.push(e);f.queue('call.invite',invite());
 assert.deepEqual(await f.core.syncUpdates(),{changedChatIds:[],cursor:1});assert.equal(f.acked(),1);assert.equal(seen[0].payload.peer.id,peer);assert.equal(seen[0].payload.peer.display_name,'Peer');
 f.queue('call.accept',{...invite(),status:'active',state:'active',actor_id:peer,answered_at:stamp});await assert.rejects(f.core.syncUpdates(),/Некорректное событие звонка/);assert.equal(f.acked(),1);
});
test('authenticated NXEK and malformed variants never enter history, preview or plaintext cache',async t=>{
 const f=await fixture(t);await f.core.sendMessage(chat,'normal text');const delivered=[];f.core.onCallKeyEnvelope=p=>delivered.push({...p,envelope:Buffer.from(p.envelope)});
 f.setPlain(wire());const row=f.addPeer();f.queue('message.new',row);await f.core.syncUpdates();assert.equal(f.acked(),1);assert.equal(delivered.length,1);assert.equal(delivered[0].senderDeviceId,peerDevice);
 assert.deepEqual((await f.core.messages(chat)).map(m=>m.text),['normal text']);assert.equal((await f.core.previewChat(chat)).messages.length,1);
 assert.ok(!(await f.core.loadOlder(chat,4)).messages.some(m=>m.id===row.message_id));
 assert.ok(!JSON.stringify(f.core.cache).includes(wire().toString('hex')));
 f.setPlain(Buffer.concat([Buffer.from('NXEK'),Buffer.from([9,9]),Buffer.alloc(80,0x7f)]));const malformed=f.addPeer();f.queue('message.new',malformed);await f.core.syncUpdates();assert.equal(f.acked(),2);assert.equal(delivered.length,1);assert.ok(!(await f.core.messages(chat)).some(m=>m.id===malformed.message_id));
 await f.core.sendCallKeyEnvelope(chat,wire());assert.ok(!JSON.stringify(f.core.cache).includes(wire().toString('hex')));assert.ok(!JSON.stringify(f.requests).includes(wire().toString('hex')));assert.equal((await f.core.messages(chat)).length,1);
});
test('call-control parser rejects wrong group lengths and non-ASCII identifiers',()=>{
 const v=wire();assert.equal(control.header(v).chatId,chat);const bad=Buffer.from(v);bad[18]|=128;assert.equal(control.header(bad),null);const wrong=Buffer.from(v);wrong.writeUInt16BE(25,14);assert.equal(control.header(wrong),null);assert.ok(control.looksLike(Buffer.from('NXEK')));
});
function fakeReset(f){const row=f.addPeer();row.type='mls_commit';row.payload={rekey:true,welcome:'AQID',commit:'BAUG'};f.queue('message.new',row);return row;}
test('direct reset journal retries exact native receipt after crash; no ACK until durable metadata',async t=>{
 const f=await fixture(t,{loseReset:true});await f.core.sendMessage(chat,'normal text');const row=fakeReset(f);await assert.rejects(f.core.syncUpdates(),e=>e.code==='network');assert.equal(f.acked(),0);
 const journal=await f.core.storage.load(f.core.cacheName());assert.equal(journal.groups[chat].pendingDirectReset.event,row.message_id);assert.equal(journal.groups[chat].dirty,true);
 const c=createNexusCore(f.options);assert.deepEqual(await c.syncUpdates(),{changedChatIds:[chat],cursor:1});assert.equal(f.attempts(),2);assert.equal(f.acked(),1);assert.equal(c.cache.groups[chat].dirty,false);assert.equal(c.cache.groups[chat].pendingDirectReset,null);assert.equal(c.cache.groups[chat].directResets[0].digest,f.receipt().digest);
 assert.deepEqual((await c.messages(chat)).map(m=>m.text),['normal text']);
});
test('direct reset journal cannot retry changed history and ambiguous roster',async t=>{
 const f=await fixture(t,{loseReset:true});await f.core.sendMessage(chat,'normal text');const row=fakeReset(f);await assert.rejects(f.core.syncUpdates());row.payload.commit='BQUF';
 const c=createNexusCore(f.options);await assert.rejects(c.syncUpdates(),e=>e.code==='direct_reset_conflict');assert.equal(f.acked(),0);assert.equal(f.attempts(),1);
 row.payload.commit='BAUG';f.setDirectRoster(true);await assert.rejects(c.syncUpdates(),e=>e.code==='direct_reset_conflict');assert.equal(f.attempts(),1);assert.equal(f.acked(),0);
});
test('marked reset recovery of old clean-blocked Desktop requires exact next peer event',async t=>{
 const f=await fixture(t);await f.core.sendMessage(chat,'normal text');await f.core.messages(chat);f.core.cache.groups[chat].blocked=true;await f.core.persistCache();fakeReset(f);
 const c=createNexusCore(f.options);await c.syncUpdates();assert.equal(f.attempts(),1);assert.equal(f.acked(),1);assert.equal(c.cache.groups[chat].blocked,false);
});
test('actual native peer replacement, lost receipt response, restart, bidirectional MLS application', {skip:!realBin},async t=>{
 const f=await fixture(t,{realBinary:realBin,loseReset:true});await f.core.sendMessage(chat,'normal text');
 await f.peerOp('joinGroup',Buffer.from(f.chatRows[0].payload.welcome,'base64').toString('hex'),f.device(),[f.device(),peerDevice]);
 await f.peerOp('process',f.chatRows[1].payload.ciphertext_hex,f.device());
 const p=await f.freshPeer();const row=f.addPeer();row.type='mls_commit';row.payload={rekey:true,welcome:Buffer.from(p.reset.welcome,'hex').toString('base64'),commit:Buffer.from(p.reset.commit,'hex').toString('base64')};f.queue('message.new',row);
 await assert.rejects(f.core.syncUpdates(),e=>e.code==='network');assert.equal(f.acked(),0);
 const c=createNexusCore(f.options);await c.syncUpdates();assert.equal(f.receipt().duplicate,true);assert.equal(f.acked(),1);assert.equal(c.cache.groups[chat].directResets[0].digest,resetFacts({id:chat,type:'direct'},row).facts.digest);
 const enc=await p.op('encrypt',Buffer.from(JSON.stringify({v:2,text:'iOS new group'})).toString('hex'));const incoming=f.addPeer();incoming.payload.ciphertext_hex=enc.data;f.queue('message.new',incoming);
 await c.syncUpdates();assert.equal(f.acked(),2);assert.equal((await c.messages(chat)).at(-1).text,'iOS new group');
 await c.sendMessage(chat,'Desktop new group');const read=await p.op('process',f.chatRows.at(-1).payload.ciphertext_hex,f.device());assert.equal(JSON.parse(Buffer.from(read.data,'hex').toString()).text,'Desktop new group');
});
