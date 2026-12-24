'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {install}=require('../electron/features.cjs');
class Fixture {
 constructor(chat={id:'g',type:'group',my_role:'owner'}){this.chat=chat;this.chats=new Map([[chat.id,chat]]);this.user={id:'me',username:'oldname'};this.requests=[];this.cache={groups:{}};}
 serial(f){return f();}
 async restore(){}
 async lookupChat(cid){assert.equal(cid,this.chat.id);return this.chat;}
 async persistSession(){}
 async request(method,route,body){this.requests.push({method,route,body});return {id:'me',username:'oldname',...body};}
}
install(Fixture,{fault:x=>Error(x),id:x=>x,userDTO:x=>x,SYSTEM_ID:'system'});
test('different actual username cannot reach PATCH; same username remains metadata-only',async()=>{
 const x=new Fixture();
 await assert.rejects(x.updateProfile({displayName:'Edited',bio:'',username:'newname'}),/ключ восстановления/);
 assert.equal(x.requests.length,0);
 await x.updateProfile({displayName:'Edited',bio:'',username:'@OLDNAME'});
 assert.deepEqual(x.requests,[{method:'PATCH',route:'/v1/users/me',body:{display_name:'Edited',bio:''}}]);
});
test('confirmed group cannot be deleted through direct deletion path',async()=>{
 const x=new Fixture();
 await assert.rejects(x.deleteDirectChat('g',true),/нельзя удалить/);
 assert.equal(x.requests.length,0);
 assert.equal(x.chats.has('g'),true);
});
