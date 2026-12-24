'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {parsePostLink,createPostLinks}=require('../electron/post-links.cjs');
const {snapshot,getLocalDiagnostics}=require('../electron/diagnostics.cjs');
const base='01J8Z9K3M4N5P6Q7R8S9T0V1W';
const uri=n=>'nexus://post/'+base+n;
test('OS post link queue accepts only canonical ULIDs, deduplicates, bounds, expires and clears without fetch',()=>{
 let time=0;const q=createPostLinks({now:()=>time,ttl:1000});
 assert.equal(parsePostLink(uri(1)),base+'1');
 for(const bad of [uri(1)+'?x=1',uri(1)+'#a','NEXUS://post/'+base+'1','nexus://post/%30'+base.slice(1)+'1','https://nexus.valhalla.zoomix-one.ru/post/'+base+'1','nexus://post/../../abc','nexus://post/../'+base+'1',uri(1)+'\n','nexus://post/8'+base.slice(1)+'1'])assert.equal(parsePostLink(bad),null);
 assert.equal(q.acceptArgs(['nexus.exe','--arg',uri(1),uri(2)]),true);
 assert.equal(q.accept(uri(1)),false);
 for(let i=3;i<6;i++)assert.equal(q.accept(uri(i)),true);
 assert.equal(q.accept(uri(6)),false);assert.equal(q.take(),base+'1');
 assert.equal(q.accept(uri(6)),true);time=1001;assert.equal(q.take(),null);
 assert.equal(q.accept(uri(7)),true);q.clear();assert.equal(q.take(),null);
});
test('diagnostic snapshot contains only allowlisted facts and excludes secret fields and paths',()=>{
 const info=snapshot({version:'0.13.0',packaged:true,platform:'win32',arch:'x64',versions:{electron:'45.8.2',chrome:'161.0.0',node:'24.0.0',secret:'token-secret'},secureStorage:true,sidecarPresent:false,protocolRegistered:true,token:'secret-token',path:'C:\\Users\\private'});
 assert.deepEqual(info,{schema:2,client:'Nexus Desktop',version:'0.13.0',packaged:true,platform:'win32',architecture:'x64',runtime:{electron:'45.8.2',chromium:'161.0.0',node:'24.0.0'},secureStorage:true,sidecarPresent:false,protocolRegistered:true});
 const bad=snapshot({version:'C:\\secret',platform:'private-host',arch:'private-arch',versions:{electron:'https://secret',node:'contains newline\nsecret'},secureStorage:'secret'});
 assert.equal(bad.version,null);assert.equal(bad.runtime.electron,null);assert.equal(bad.runtime.node,null);assert.equal(bad.secureStorage,null);assert.equal(bad.platform,'other');
 const facts=getLocalDiagnostics({app:{getVersion:()=> '0.13.0',isPackaged:true,isDefaultProtocolClient:()=>true},safeStorage:{isEncryptionAvailable:()=>true,getSelectedStorageBackend:()=> 'basic_text'},sidecarExists:()=>true});
 assert.equal(facts.secureStorage,false);assert.equal(facts.sidecarPresent,true);assert.equal(facts.protocolRegistered,true);
});
