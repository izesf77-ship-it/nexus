'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {install}=require('../electron/features.cjs');
const id=x=>{if(typeof x!=='string'||!x)throw Error('bad id');return x};
const fault=x=>Error(x);
class Fixture{
 constructor(chat){this.chat=chat;this.chats=new Map([[chat.id,chat]]);this.user={id:'me'};this.cache={groups:{}};this.calls=[];this.drafts={[chat.id]:'draft',other:'untouched'};this.storage={load:async()=>this.drafts,write:async()=>{}}}
 serial(f){return f()} async restore(){}
 async lookupChat(cid){if(cid!==this.chat.id||!this.chats.has(cid))throw Error('unknown chat');return this.chat}
 async request(method,route,body){this.calls.push({method,route,body});if(method==='PATCH'){this.chat={...this.chat,title:body.title};return this.chat}if(method==='POST'){this.chat={...this.chat,unread_count:0,last_read_seq:body.seq};return{status:'ok',last_read_seq:body.seq}}return null}
 mapChat(c){return c}
 async persistCache(){}
}
install(Fixture,{id,fault,SYSTEM_ID:'system'});
test('explicit read only acknowledges authenticated chat head, and rejects unresolved MLS',async()=>{
 const x=new Fixture({id:'c',type:'direct',last_seq:7,unread_count:3,last_read_seq:4});assert.equal((await x.markChatRead('c')).unread_count,0);assert.deepEqual(x.calls,[{method:'POST',route:'/v1/chats/c/read',body:{seq:7}}]);
 const blocked=new Fixture({id:'c',last_seq:7,last_read_seq:4});blocked.cache.groups.c={items:[{seq:5,status:'encrypted'}]};await assert.rejects(blocked.markChatRead('c'),/неподтверждённые/);assert.equal(blocked.calls.length,0);
 await assert.rejects(blocked.markChatRead('other'));assert.equal(blocked.calls.length,0);
});
test('rename requires actual group owner/admin and validates target',async()=>{
 const x=new Fixture({id:'g',type:'group',title:'old',my_role:'owner'});assert.equal((await x.renameChat('g',' Новая ')).title,'Новая');assert.equal(x.chats.get('g').title,'Новая');
 const y=new Fixture({id:'g',type:'group',my_role:'member'});await assert.rejects(y.renameChat('g','no'));assert.equal(y.calls.length,0);
});
test('direct deletion requires confirmation, preserves ratchet cursor and other local data',async()=>{
 const x=new Fixture({id:'c',type:'direct',peer:{id:'friend'}});x.cache.groups.c={cursor:7,items:[{text:'secret'}],canSend:true};x.cache.groups.other={items:[{text:'untouched'}]};
 await assert.rejects(x.deleteDirectChat('c',false));assert.equal(x.calls.length,0);
 assert.equal(await x.deleteDirectChat('c',true),true);assert.deepEqual(x.calls,[{method:'DELETE',route:'/v1/chats/c',body:undefined}]);assert.equal(x.chats.has('c'),false);assert.equal(x.cache.groups.c.cursor,7);assert.deepEqual(x.cache.groups.c.items,[]);assert.equal(x.cache.groups.c.canSend,false);assert.equal(x.cache.groups.other.items[0].text,'untouched');assert.deepEqual(x.drafts,{other:'untouched'});
 for(const chat of [{id:'c',type:'group'},{id:'c',type:'direct',saved:true},{id:'c',type:'direct',official:true},{id:'c',type:'direct',peer:{id:'me'}}]){const y=new Fixture(chat);await assert.rejects(y.deleteDirectChat('c',true));assert.equal(y.calls.length,0);}
 const pending=new Fixture({id:'c',type:'direct',peer:{id:'friend'}});pending.cache.groups.c={pending:{}};await assert.rejects(pending.deleteDirectChat('c',true));assert.equal(pending.calls.length,0);
});
