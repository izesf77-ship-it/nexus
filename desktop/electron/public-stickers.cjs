'use strict';
const crypto=require('node:crypto'),wire=require('./sticker-pack-crypto.cjs');
const {inspect,sha}=require('./sticker-format.cjs'),aead=require('./chacha-aead.cjs');
const route='/v1/stickers/',books=new WeakMap(),pending=new Map();
const empty=()=>({installed:[],favorites:[],order:[]});
function check(ok){if(!ok)throw Error('Не удалось проверить стикеры')}
function prefs(v){
 for(const k of ['installed','favorites','order']){
  const a=v[k];check(Array.isArray(a)&&a.length<=2048&&new Set(a).size===a.length&&a.every(s=>typeof s==='string'&&s.length&&Buffer.byteLength(s)<=128));
 }
 return v;
}
function validate(doc){
 const ids=new Set(),digest=/^[a-f0-9]{64}$/;
 check(Array.isArray(doc.packs)&&doc.packs.length<=256&&(doc.version===0?!doc.packs.length:wire.revision(doc.version)));
 for(const p of doc.packs){
  check(/^builtin-public-[a-z0-9-]{1,49}$/.test(p.id)&&!ids.has(p.id)&&wire.label(p.title,true)&&wire.label(p.author,true)&&wire.revision(p.version));
  ids.add(p.id);
  check(['category','license','attribution','description','source','licenseUrl'].every(k=>typeof p[k]==='string'));
  check(Array.isArray(p.stickers)&&p.count===p.stickers.length&&p.count>=1&&p.count<=100);
  for(const s of p.stickers){
   check(/^nx-[0-9a-f]{32}$/.test(s.id)&&!ids.has(s.id)&&s.packId===p.id);ids.add(s.id);
   check(['png','webp'].includes(s.format)&&digest.test(s.sha256)&&digest.test(s.preview)&&(s.format==='png')===(s.preview===s.sha256));
   check([s.width,s.height].every(x=>Number.isInteger(x)&&x>0&&x<=512));
   check([s.emoji,s.keywords].every(a=>Array.isArray(a)&&a.length<=128&&a.every(x=>typeof x==='string'&&x.length<=256)));
  }
  check(p.stickers.some(s=>s.id===p.cover));
 }
 return doc;
}
async function download(c,path,max){
 const r=await c.fetch(c.base+route+path,{redirect:'error',credentials:'omit',signal:AbortSignal.timeout(15000)});
 check(r.ok&&Number(r.headers.get('content-length'))<=max);
 const chunks=[];let n=0;
 for await(const b of r.body){n+=b.length;check(n<=max);chunks.push(Buffer.from(b))}
 return JSON.parse(Buffer.concat(chunks).toString('utf8'));
}
async function library(c,accountKey,change){
 const k=await accountKey(c),aad=Buffer.from('nexus-sticker-library-v1|'+c.user.id);
 try{
  const path=route+'library',r=await c.request('GET',path);
  check(Number.isSafeInteger(r.revision)&&r.revision>=0);
  let value=empty();
  if(r.revision){
   const b=wire.b64(r.blob,30,131072);
   value=prefs(JSON.parse(Buffer.from(aead.open(k,b.subarray(0,12),aad,b.subarray(12))).toString()));
  }else check(r.blob==='');
  if(change){
   change(value);
   const n=crypto.randomBytes(12),plain=Buffer.from(JSON.stringify(prefs(value)));check(plain.length<=131044);
   const blob=Buffer.concat([n,aead.seal(k,n,aad,plain)]).toString('base64');
   const ack=await c.request('PUT',path,{revision:r.revision,blob});
   check(ack.revision===r.revision+1&&ack.blob===blob);
  }
  return value;
 }finally{k.fill(0)}
}
async function book(c,scope){
 const cached=books.get(c);
 if(cached?.scope===scope)return cached;
 const doc=validate(await c.storage.load('catalog-'+scope+'.bin')??{version:0,packs:[]});
 const b={scope,doc};books.set(c,b);return b;
}
function find(doc,id){
 for(const pack of doc.packs){const item=pack.stickers.find(s=>s.id===id);if(item)return {pack,item}}
 throw Error('Обновите каталог стикеров');
}
async function asset(c,s,preview,local){
 const hash=preview?s.preview:s.sha256,key='public-'+hash+'.bin';
 if(!local&&pending.has(hash))return pending.get(hash);
 const task=(async()=>{
  let src=await c.storage.load(key);
  if(!src&&local)return null;
  const cached=!!src;
  if(!src)src=await download(c,'assets/'+hash,700000);
  const bytes=wire.b64(src.data,1,524288);check(sha(bytes)===hash);
  const fmt=preview?'png':s.format,info=inspect(bytes,'image/'+fmt);
  check(info.width===s.width&&info.height===s.height&&info.animated===(fmt==='webp'));
  if(!cached)await c.storage.write(key,{data:src.data});
  return new Uint8Array(bytes);
 })();
 if(local)return task;
 pending.set(hash,task);
 try{return await task}finally{pending.delete(hash)}
}
async function reference(c,scope,meta,bytes,mime){
 const {pack,item}=find((await book(c,scope)).doc,meta.stickerId);
 check(meta.packId===pack.id&&mime==='image/png'&&sha(bytes)===item.preview);
 const ref=wire.ref({v:1,builtIn:true,id:pack.id,title:pack.title,author:pack.author,revision:pack.version,stickerIDs:[item.id]});
 check(ref);return ref;
}
function install(P,wrap,scopeOf,accountKey){
 const mutate=wrap(async function(act,id){
  const scope=scopeOf(this),b=await book(this,scope),name='public-library-'+scope+'.bin';
  const state=await this.storage.load(name)??{prefs:empty(),recent:[]};
  let offline=false,unsynced=false;
  if(act==='sync'){
   try{
    const doc=validate(await download(this,'catalog',4194304));check(doc.version>=b.doc.version);
    await this.storage.write('catalog-'+scope+'.bin',doc);b.doc=doc;
   }catch{offline=true}
   try{state.prefs=await library(this,accountKey)}catch{unsynced=true}
  }else if(act==='recent'){
   find(b.doc,id);state.recent=[id,...state.recent.filter(x=>x!==id)].slice(0,50);
  }else if(act!=='cached'){
   const fav=act==='favorite'||act==='unfavorite';
   if(fav)find(b.doc,id);else check(b.doc.packs.some(p=>p.id===id));
   state.prefs=await library(this,accountKey,p=>{
    const drop=list=>list.filter(x=>x!==id);
    if(fav)p.favorites=act==='favorite'?[id,...drop(p.favorites)]:drop(p.favorites);
    else if(act==='remove'){p.installed=drop(p.installed);p.order=drop(p.order)}
    else{check(act==='install'||act==='first');p.installed=[id,...drop(p.installed)];p.order=[id,...drop(p.order)]}
   });
  }
  if(act!=='cached')await this.storage.write(name,state);
  return {...state,doc:b.doc,offline,unsynced};
 });
 P.publicStickers=async function(act,id){
  if(!['preview','animation','local','send'].includes(act))return mutate.call(this,act,id);
  const scope=scopeOf(this),b=await book(this,scope);
  const {item}=find(b.doc,id);
  const bytes=await asset(this,item,act==='preview'||act==='send',act==='local'||act==='send');
  check(scope===scopeOf(this));return bytes;
 };
}
module.exports={install,reference,validate,library,asset};
