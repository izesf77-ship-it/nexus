'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {createScreenLock}=require('../electron/screen-lock.cjs');
function fixture(){
 let value=null,time=1800000000000;
 const storage={async load(){return value},async write(k,data){value=data},async remove(){value=null}};
 return {storage,open:()=>createScreenLock(storage,()=>{},()=>time),tick(){time+=5001}};
}
test('local lock survives restarts, has persistent throttling and requires the old code to disable',async()=>{
 const f=fixture(),first=await f.open();
 assert.equal(first.status().enabled,false);
 await assert.rejects(first.perform('enable','12345'));
 await first.perform('enable','123456');
 assert.deepEqual(Object.keys(await f.storage.load()).sort(),['attempts','hash','salt','until']);
 const next=await f.open();
 assert.equal(next.status().locked,true);
 await assert.rejects(next.perform('enable','111111'));
 await assert.rejects(next.perform('disable','123456'));
 for(let i=0;i<3;i++)assert.equal((await next.perform('unlock','111111')).locked,true);
 const last=await f.open();
 assert.equal((await last.perform('unlock','123456')).wait,5);
 f.tick();
 assert.equal((await last.perform('unlock','123456')).locked,false);
 assert.equal((await last.perform('disable','000000')).enabled,true);
 assert.equal((await last.perform('disable','123456')).enabled,false);
 assert.equal((await f.open()).status().enabled,false);
});
test('lock wins when verification races suspension, parallel checks are rejected',async()=>{
 const f=fixture(),gate=await f.open();
 await gate.perform('enable','654321');
 gate.lock();
 const operation=gate.perform('unlock','654321');
 await assert.rejects(gate.perform('unlock','123123'));
 gate.lock();
 assert.equal((await operation).locked,true);
 f.storage.write=async()=>{throw Error('full')};
 await assert.rejects(gate.perform('unlock','654321'));
 assert.equal(gate.status().locked,true);
 await assert.rejects(createScreenLock({load:async()=>({})},()=>{}));
});
