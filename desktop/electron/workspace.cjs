'use strict';
// Workspace v1. The companion Swift implementation is in WorkspaceSync.swift.
// This module is invoked only inside the authenticated serial core.
const {randomUUID}=require('node:crypto');
const {isDeepStrictEqual:same}=require('node:util');
const history=require('./saved-history.cjs');
const route='/v1/users/me/workspace';
const chat=/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/;
const uuid=/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const object=v=>!!v&&typeof v==='object'&&!Array.isArray(v);
const empty=()=>({version:1,drafts:{},folders:{},notes:{}});
function ensure(ok){if(!ok)throw Error('Не удалось проверить личные данные')}
function validate(doc){
 ensure(object(doc)&&doc.version===1&&object(doc.drafts)&&object(doc.notes)&&object(doc.folders));
 ensure(Object.keys(doc.drafts).length<=1000&&Object.keys(doc.folders).length<=200&&Object.keys(doc.notes).length<=4000);
 for(const [id,text] of Object.entries(doc.drafts))
  ensure(chat.test(id)&&typeof text==='string'&&text.length>0&&Buffer.byteLength(text)<=16000);
 for(const [key,n] of Object.entries(doc.notes))
  ensure(uuid.test(key)&&object(n)&&typeof n.text==='string'&&n.text.length&&typeof n.tag==='string'&&Array.from(n.tag).length<=64&&
   typeof n.done==='boolean'&&typeof n.task==='boolean'&&(n.chat===undefined||typeof n.chat==='string'));
 for(const [key,f] of Object.entries(doc.folders))
  ensure(uuid.test(key)&&object(f)&&key===f.id&&typeof f.name==='string'&&f.name.length&&Array.from(f.name).length<=60&&
   Array.isArray(f.chats)&&f.chats.every(c=>typeof c==='string'));
 return doc;
}
function current(book,all){
 const w=empty();
 for(const [k,v] of Object.entries(all))if(chat.test(k)&&v)w.drafts[k]=v;
 for(const f of book.folders){ensure(uuid.test(f.id));w.folders[f.id]={id:f.id,name:f.name,chats:f.chats}}
 for(const i of book.items)if(i.kind==='task'||i.kind==='note'){
  ensure(uuid.test(i.id));w.notes[i.id]={text:i.text,tag:i.tag||'',task:i.kind==='task',done:!!i.done,...(i.chat?{chat:i.chat}:{})};
 }
 return validate(w);
}
function merge(local,remote,base){
 const out=structuredClone(remote);
 for(const field of ['notes','folders','drafts']){
  for(const key of new Set([...Object.keys(local[field]),...Object.keys(base[field])])){
   const mine=local[field][key],other=remote[field][key],old=base[field][key];
   if(same(mine,old)||same(mine,other))continue;
   if(same(other,old)){
    if(mine===undefined)delete out[field][key];else out[field][key]=mine;
   }else if(field==='drafts'){
    if(mine){
     const n={text:mine,tag:'Черновик',task:false,done:false,chat:key};
     if(!Object.values(out.notes).some(v=>same(v,n)))out.notes[randomUUID()]=n;
    }
   }else throw Error('Одновременная правка папки или заметки');
  }
 }
 return validate(out);
}
async function exchange(c,owner,book,all){
 const key=c.savedRoot;
 ensure(c.user?.id===owner&&key);
 const local=current(book,all);
 const remote=await c.request('GET',route);
 let revision=remote.revision;
 ensure(Number.isSafeInteger(revision)&&revision>=0&&revision<Number.MAX_SAFE_INTEGER&&revision>=(book.revision??0));
 const aad=n=>'workspace.v1/'+n;
 let other=empty();
 if(revision!==0||remote.blob!==''){
  ensure(typeof remote.blob==='string'&&remote.blob.length<=699052);
  const bytes=Buffer.from(remote.blob,'base64');
  ensure(bytes.length<=524288);
  const raw=history.open(key,owner,aad(revision),owner,bytes);
  ensure(raw);
  other=validate(JSON.parse(raw.toString('utf8')));
 }
 const next=merge(local,other,validate(book.base??empty()));
 if(!same(next,other)){
  const plain=Buffer.from(JSON.stringify(next),'utf8');
  ensure(plain.length<=524254);
  const blob=history.seal(key,owner,aad(revision+1),plain).toString('base64');
  const ack=await c.request('PUT',route,{revision,blob});
  ensure(ack.revision===revision+1&&ack.blob===blob);
  revision++;
 }
 ensure(c.user?.id===owner);
 const items=book.items.filter(i=>i.kind==='reminder'||i.kind==='send');
 for(const [id,n] of Object.entries(next.notes)){
  items.push({id,text:n.text,kind:n.task?'task':'note',tag:n.tag,done:n.done,chat:n.chat});
 }
 const raw=JSON.stringify({...book,base:next,revision,items,folders:Object.values(next.folders)});
 ensure(Buffer.byteLength(raw)<=2000000);
 return {raw,drafts:next.drafts};
}
module.exports={exchange};
