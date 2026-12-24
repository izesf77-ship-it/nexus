'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {Calls,decodeCall,credentials,install,LIVE_URL}=require('../electron/call-lifecycle.cjs');
const me='01J8Z9K3M4N5P6Q7R8S9T0V1W1',peer='01J8Z9K3M4N5P6Q7R8S9T0V1W2',device='01J8Z9K3M4N5P6Q7R8S9T0V1W3',otherDevice='01J8Z9K3M4N5P6Q7R8S9T0V1W4',chatId='01J8Z9K3M4N5P6Q7R8S9T0V1W5',callId='01J8Z9K3M4N5P6Q7R8S9T0V1W6';
const now=Date.parse('2026-12-24T10:00:00Z'),time=new Date(now).toISOString();
const wire=(p={})=>({call_id:callId,chat_id:chatId,initiator_id:me,kind:'audio',status:'ringing',started_at:time,ring_expires_at:new Date(now+30000).toISOString(),peer:{id:peer,display_name:'Собеседник'},...p});
const token=(p={})=>Buffer.from(JSON.stringify({alg:'HS256'})).toString('base64url')+'.'+Buffer.from(JSON.stringify({sub:device,exp:now/1000+600,video:{room:callId,roomJoin:true,canPublish:true,canSubscribe:true},...p})).toString('base64url')+'.sig';
const live=(p={})=>({url:LIVE_URL,room:callId,identity:device,expires_at:new Date(now+600000).toISOString(),token:token(),...p});
function fixture(reply){const requests=[],native=[],envelopes=[];const group={canSend:true,blocked:false,dirty:false};let epoch=1;const chat={id:chatId,type:'direct',peer:{id:peer}};const core={user:{id:me},device:{id:device,key:'fixture-key'},ready:true,request:async(...a)=>{requests.push(a);return reply(...a);},lookupChat:async()=>chat,sync:async()=>{},group:()=>group,command:async()=>({exists:true,epoch,members:[device,otherDevice]}),statePath:()=>'/fixture',native:async p=>{native.push({op:p.op,epoch:p.epoch,lease:p.lease});if(p.op==='callKeyRetire')return{retired:true};if(p.op==='callKeyCheck')return{valid:true};if(p.op==='callKeyExport'||p.op==='callKeyAccept')return{key:'a'.repeat(64),epoch};if(p.op==='callKeyEnvelope')return{envelope:'4e58454b'+'00'.repeat(112)};throw Error('wrong op');},sendCallKeyEnvelopeInternal:async(_cid,bytes)=>envelopes.push(Buffer.from(bytes))};return{core,requests,native,envelopes,setEpoch:n=>{epoch=n}};}
test('call history DTO strips credentials, validates kind and self/other peer',async()=>{
 const f=fixture(()=>({calls:[wire({livekit:live()})],has_more:false}));const c=new Calls(f.core);const page=await c.history(undefined,20);
 assert.equal(page.calls.length,1);assert.equal(page.calls[0].peer.id,peer);assert.equal(page.calls[0].livekit,undefined);assert.equal(JSON.stringify(page).includes('sig'),false);assert.equal(f.requests[0][1],'/v1/calls/history?limit=20');
 assert.equal(decodeCall(wire({initiator_id:peer,peer:{id:me}}),me).peer,undefined);
 assert.throws(()=>decodeCall(wire({kind:'unknown'}),me));
 await assert.rejects(c.history('bad',1000));assert.equal(f.requests.length,1);
});
test('released calls fail closed, no request, no media grant, no unauthenticated history',async()=>{
 const f=fixture(()=>{throw Error('must not fetch')});const c=new Calls(f.core);
 assert.equal(c.capability().enabled,false);await assert.rejects(c.start(chatId,'audio'),/отключены/);await assert.rejects(c.grant(callId),/отключены/);assert.equal(f.requests.length,0);f.core.user=null;await assert.rejects(c.history());
});
test('staging create -> active -> authenticated NXEK -> grant -> epoch invalidation -> end; no repeated grant',async()=>{
 let status='ringing';const f=fixture((method,path)=>{if(path.endsWith('/calls'))return wire();if(path.endsWith('/end'))return wire({status:'ended',ended_at:time});if(path.endsWith('/'+callId))return wire({status,livekit:live()});throw Error(path);});
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await c.start(chatId,'audio');assert.equal(c.snapshot().stage,'outgoing');await assert.rejects(c.grant(callId));
 status='active';await c.poll();assert.equal(c.snapshot().stage,'handshake');assert.equal(f.envelopes.length,1);await assert.rejects(c.grant(callId));const envelope=Buffer.from('4e58454b'+'00'.repeat(112),'hex');
 c.envelope({chatId,senderId:me,senderDeviceId:device,envelope});await c.poll();await assert.rejects(c.grant(callId));
 c.envelope({chatId,senderId:peer,senderDeviceId:otherDevice,envelope});assert.equal(envelope[0],0x4e);await c.poll();assert.equal(c.snapshot().stage,'secured');assert.equal(c.snapshot().mediaEpoch,1);
 const grant=await c.grant(callId);assert.equal(grant.peerDevice,otherDevice);assert.equal(grant.key,'a'.repeat(64));assert.equal(JSON.stringify(c.snapshot()).includes(grant.key),false);await assert.rejects(c.grant(callId));
 f.setEpoch(2);await c.epochChanged(chatId,2);await assert.rejects(c.grant(callId));await c.poll();assert.equal(c.snapshot().stage,'handshake');assert.equal(f.envelopes.length,2);
 await c.control(callId,'end');assert.equal(c.snapshot().stage,'terminal');assert.equal(c.key,null);await c.event({chat_id:chatId,payload:wire({status:'active'})});assert.equal(c.snapshot().stage,'terminal');
});
test('ambiguous outgoing create uses same client_call_id, cancel is server-confirmed',async()=>{
 let tries=0;const f=fixture((_m,p)=>{if(p.endsWith('/calls')){if(!tries++)throw Object.assign(Error('offline'),{code:'network'});return wire();}if(p.endsWith('/cancel'))return wire({status:'ended'});throw Error(p);});
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await assert.rejects(c.start(chatId,'audio'));await c.start(chatId,'audio');
 assert.equal(f.requests[0][2].client_call_id,f.requests[1][2].client_call_id);await c.control(callId,'cancel');assert.equal(c.snapshot().stage,'terminal');
});
test('incoming event, explicit reject, stale replay and accept blocked before media; terminal never grants',async()=>{
 const inc=wire({initiator_id:peer});const f=fixture((_m,p)=>{if(p.endsWith('/reject'))return {...inc,status:'declined'};if(p.endsWith('/accept'))return {...inc,status:'active'};throw Error(p);});
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await c.event({chat_id:chatId,payload:inc});assert.equal(c.snapshot().stage,'incoming');assert.equal(f.requests.length,0);
 await assert.rejects(c.grant(callId));await c.control(callId,'reject');assert.equal(c.snapshot().call.status,'declined');await c.event({chat_id:chatId,payload:inc});assert.equal(c.snapshot().stage,'terminal');
 const d=new Calls(f.core,{enabled:true,clock:()=>now});await d.event({chat_id:chatId,payload:inc});await d.control(callId,'accept');assert.equal(d.snapshot().stage,'handshake');await assert.rejects(d.grant(callId));
});
test('reject malicious LiveKit URL, room, identity and claims binding',()=>{
 const c=decodeCall(wire(),me);assert.equal(credentials(wire({livekit:live()}),c,device,now).url,LIVE_URL);
 for(const bad of [{url:'wss://evil.test/livekit'},{identity:otherDevice},{room:chatId},{token:token({sub:otherDevice})},{token:token({video:{room:chatId,roomJoin:true,canPublish:true,canSubscribe:true}})}])assert.throws(()=>credentials(wire({livekit:live(bad)}),c,device,now));
});
test('core installation defaults disabled; signed-out reset wipes ephemeral state',async()=>{
 class Core{constructor(){const f=fixture(()=>({calls:[],has_more:false}));Object.assign(this,f.core)}serial(fn){return fn()}async restore(){}resetMemory(){this.user=null;this.ready=false;}}
 install(Core);const c=new Core();assert.equal((await c.getCallCapabilities()).enabled,false);await assert.rejects(c.startCall(chatId,'audio'));await c.callHistory();c.resetMemory();await assert.rejects(c.callHistory());
});
test('failed network end intent tombstones locally: polling cannot reacquire key or grant',async()=>{
 let endTries=0;const f=fixture((_m,p)=>{if(p.endsWith('/calls'))return wire();if(p.endsWith('/end')){if(!endTries++)throw Object.assign(Error('offline'),{code:'network'});return wire({status:'ended'});}if(p.endsWith('/'+callId))return wire({status:'active',livekit:live()});throw Error(p);});
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await c.start(chatId,'audio');await c.poll();c.envelope({chatId,senderId:peer,senderDeviceId:otherDevice,envelope:Buffer.from('4e58454b'+'00'.repeat(112),'hex')});await c.poll();assert.equal(c.snapshot().stage,'secured');await c.control(callId,'end');assert.equal(c.snapshot().stage,'terminal');assert.equal(c.key,null);await assert.rejects(c.grant(callId));const exports=f.native.filter(n=>n.op==='callKeyExport').length;await c.poll();assert.equal(c.snapshot().call.status,'ended');assert.equal(f.native.filter(n=>n.op==='callKeyExport').length,exports);
});
test('host lease is random per restored session and must be checked before every grant; retirement precedes network intent',async()=>{
 const order=[];
 const f=fixture((_m,p)=>{if(p.endsWith('/calls'))return wire();if(p.endsWith('/end')){order.push('server:end');assert.equal(order.at(-2),'native:callKeyRetire');return wire({status:'ended'});}return wire({status:'active',livekit:live()});});
 const original=f.core.native;f.core.native=async p=>{order.push('native:'+p.op);return original(p);};
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await c.start(chatId,'audio');await c.poll();c.envelope({chatId,senderId:peer,senderDeviceId:otherDevice,envelope:Buffer.from('4e58454b'+'00'.repeat(112),'hex')});await c.poll();await c.grant(callId);
 assert.equal(order.at(-1),'native:callKeyCheck');const lease=f.native[0].lease;assert.match(lease,/^[a-f0-9]{32}$/);assert.ok(f.native.every(n=>n.lease===lease));
 await c.control(callId,'end');const c2=new Calls(f.core,{enabled:true,clock:()=>now});c2.account();assert.notEqual(c2.lease,lease);
});
test('equal-epoch MLS reset or expired native registry permanently stops local media instead of rederiving',async()=>{
 const f=fixture((_m,p)=>p.endsWith('/calls')?wire():p.endsWith('/end')?wire({status:'ended'}):wire({status:'active',livekit:live()}));
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await c.start(chatId,'audio');await c.poll();c.envelope({chatId,senderId:peer,senderDeviceId:otherDevice,envelope:Buffer.from('4e58454b'+'00'.repeat(112),'hex')});await c.poll();assert.equal(c.snapshot().stage,'secured');
 await c.epochChanged(chatId,null);assert.equal(c.snapshot().stage,'terminal');assert.equal(c.key,null);assert.ok(f.native.some(n=>n.op==='callKeyRetire'));await assert.rejects(c.grant(callId));await c.poll();assert.equal(c.snapshot().call.status,'ended');
 const state=fixture((_m,p)=>p.endsWith('/calls')?wire():wire({status:'active',livekit:live()}));
 const d=new Calls(state.core,{enabled:true,clock:()=>now});await d.start(chatId,'audio');await d.poll();d.envelope({chatId,senderId:peer,senderDeviceId:otherDevice,envelope:Buffer.from('4e58454b'+'00'.repeat(112),'hex')});await d.poll();
 const normal=state.core.native;state.core.native=async p=>{if(p.op==='callKeyCheck')throw Error('expired');return normal(p);};
 await assert.rejects(d.grant(callId));assert.equal(d.snapshot().stage,'terminal');assert.equal(d.key,null);assert.ok(state.native.some(n=>n.op==='callKeyRetire'));
});
test('native retirement persistence failure blocks further live enablement for the session',async()=>{
 const f=fixture((_m,p)=>p.endsWith('/calls')?wire():p.endsWith('/cancel')?wire({status:'ended'}):wire());const normal=f.core.native;
 f.core.native=async p=>{if(p.op==='callKeyRetire')throw Error('disk error');return normal(p);};
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await c.start(chatId,'audio');await c.control(callId,'cancel');assert.equal(c.snapshot().stage,'terminal');assert.equal(c.capability().enabled,false);await assert.rejects(c.start(chatId,'audio'),/заблокированы/);
});
test('pending canonical MLS direct reset refuses media grant and retires the old call locally',async()=>{
 const f=fixture((_m,p)=>p.endsWith('/calls')?wire():wire({status:'active',livekit:live()}));
 const c=new Calls(f.core,{enabled:true,clock:()=>now});await c.start(chatId,'audio');await c.poll();c.envelope({chatId,senderId:peer,senderDeviceId:otherDevice,envelope:Buffer.from('4e58454b'+'00'.repeat(112),'hex')});await c.poll();
 const group=f.core.group();group.pendingDirectReset={journal:true};await assert.rejects(c.grant(callId));assert.equal(c.snapshot().stage,'terminal');assert.equal(c.key,null);
});
