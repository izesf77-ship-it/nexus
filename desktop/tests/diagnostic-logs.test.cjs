'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs/promises');
const os=require('node:os');
const path=require('node:path');
const {createDiagnosticLogs,markStatus,installLogIPC}=require('../electron/diagnostic-logs.cjs');
const {createNexusCore}=require('../electron/core.cjs');
const forbidden=['secret-raw-token','secret-message-body','secret-account-id','private@example.test','/private/secret-path','https://private.example','forbidden_unique_code'];
function noSecrets(logs){
 const raw=JSON.stringify(logs.snapshot());
 for(const literal of forbidden)assert.ok(!raw.includes(literal));
 for(const entry of logs.snapshot().entries){assert.ok(Object.keys(entry).every(k=>['at','level','area','code','status'].includes(k)));assert.ok(Number.isSafeInteger(entry.at));}
}
test('ring bounded, clones output, fixed enums, no raw error or malicious accessors, generation clear',()=>{
 let time=100;const logs=createDiagnosticLogs({capacity:3,now:()=>time++});
 const err=Object.assign(new Error(forbidden.join(' ')),{code:'forbidden_unique_code',url:'https://private.example',token:'secret-raw-token'});
 logs.failure('api',markStatus(err,502));assert.deepEqual(logs.snapshot().entries[0],{at:100,level:'error',area:'api',code:'api_failed',status:502});
 let read=false;const malicious=Object.create(null,{code:{get(){read=true;throw Error('private@example.test')}}});logs.failure('ipc',malicious);assert.equal(read,false);
 assert.equal(logs.record('error','private@example.test','api_failed'),false);
 assert.equal(logs.record('error','api','secret-raw-token'),false);
 logs.failure('sync',{code:'network',body:'secret-message-body'});logs.failure('mls',{code:'process_failed'});
 assert.equal(logs.snapshot().dropped,1);assert.equal(logs.snapshot().entries.length,3);noSecrets(logs);
 const seen=logs.snapshot();seen.entries[0].code='secret-raw-token';assert.notEqual(logs.snapshot().entries[0].code,seen.entries[0].code);
 const epoch=logs.generation();assert.equal(logs.clear(),true);assert.equal(logs.failure('api',{code:'network'},epoch),false);assert.deepEqual(logs.snapshot(),{entries:[],dropped:0});
});
test('read/clear IPC requires trusted top frame and exposes no write path or raw inputs',async()=>{
 const logs=createDiagnosticLogs(),handlers=new Map(),event={verified:true};
 installLogIPC({logs,ipcMain:{handle:(k,v)=>handlers.set(k,v)},validate:e=>{if(e!==event)throw Error('bad frame')}});
 assert.deepEqual([...handlers.keys()],['nexus:getDiagnosticLogs','nexus:clearDiagnosticLogs']);
 logs.record('info','auth','auth_completed');
 await assert.rejects(handlers.get('nexus:getDiagnosticLogs')({verified:true}));
 await assert.rejects(handlers.get('nexus:clearDiagnosticLogs')({verified:true}));
 assert.equal((await handlers.get('nexus:getDiagnosticLogs')(event,{code:'secret-raw-token'})).entries.length,1);
 assert.equal(await handlers.get('nexus:clearDiagnosticLogs')(event),true);
 assert.deepEqual(await handlers.get('nexus:getDiagnosticLogs')(event),{entries:[],dropped:0});
});
test('actual core request, sign-in, sync, send and native failures emit safe real metadata, account boundary clears',async t=>{
 const dir=await fs.mkdtemp(path.join(os.tmpdir(),'nx-log-'));t.after(()=>fs.rm(dir,{recursive:true,force:true}));
 const logs=createDiagnosticLogs();let mode='reject';
 const c=createNexusCore({appDataPath:dir,safeStorage:{isEncryptionAvailable:()=>true,getSelectedStorageBackend:()=> 'fixture',encryptString:x=>Buffer.from(x),decryptString:x=>x.toString()},apiBase:'http://127.0.0.1:12345',logs,cryptoAdapter:async()=>{throw Object.assign(Error(forbidden.join(' ')),{code:'process_failed'})},fetchImpl:async()=>{
 if(mode==='network')throw Error(forbidden.join(' '));
 return new Response(JSON.stringify({code:'forbidden_unique_code',message:forbidden.join(' ')}),{status:403,headers:{'Content-Type':'application/json'}});
 }});
 await assert.rejects(c.request('GET','/v1/secret-account-id?email=private@example.test',undefined,false));
 assert.ok(logs.snapshot().entries.some(x=>x.area==='api'&&x.code==='api_failed'&&x.status===403));
 await assert.rejects(c.signIn({username:'fixture',recoveryKey:'AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT'}));
 assert.ok(logs.snapshot().entries.some(x=>x.area==='auth'&&x.code==='auth_failed'&&x.status===403));
 await assert.rejects(c.syncUpdates());await assert.rejects(c.sendMessage('secret-account-id','secret-message-body'));
 await assert.rejects(c.native({op:'process',key:'secret-raw-token',state:'/private/secret-path'}));
 mode='network';await assert.rejects(c.request('GET','/v1/secret-account-id',undefined,false));
 const e=logs.snapshot().entries;for(const area of ['api','auth','sync','send','mls'])assert.ok(e.some(x=>x.area===area));
 assert.ok(e.some(x=>x.area==='api'&&x.code==='network'));
 noSecrets(logs);
 // Explicit sign out is a boundary even after a failed sign-in.
 await c.signOut();assert.deepEqual(logs.snapshot().entries.map(x=>[x.area,x.code]),[['auth','signout_completed']]);
 logs.record('warn','sync','sync_failed');c.user={id:'secret-account-id'};c.resetMemory();assert.deepEqual(logs.snapshot(),{entries:[],dropped:0});
});

test('deferred old-account request cannot repopulate cleared ring after boundary',async t=>{
 const dir=await fs.mkdtemp(path.join(os.tmpdir(),'nx-log-boundary-'));t.after(()=>fs.rm(dir,{recursive:true,force:true}));
 const logs=createDiagnosticLogs();let reject,entered;
 const started=new Promise(resolve=>{entered=resolve;});
 const c=createNexusCore({appDataPath:dir,safeStorage:{},apiBase:'http://127.0.0.1:12345',logs,fetchImpl:()=>new Promise((_resolve,r)=>{reject=r;entered()})});
 c.user={id:'secret-account-id'};
 const old=c.request('GET','/v1/hidden',undefined,false);await started;
 c.resetMemory();logs.record('info','auth','auth_completed');reject(Error('secret-raw-token'));
 await assert.rejects(old);
 assert.deepEqual(logs.snapshot().entries.map(x=>[x.level,x.area,x.code]),[['info','auth','auth_completed']]);
});
