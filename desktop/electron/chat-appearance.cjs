'use strict';
const crypto=require('node:crypto');
const WALLPAPERS=new Set(['nexus','rose','sky','lavender','sunset','mint','waves','grid','snow','lines','granite','midnight']);
const MAX_CHAT_APPEARANCES=1000;
const FIELDS=new Set(['presetId','dim','incoming','outgoing','outgoingEnd','photo']);
function luminance(n){return [16,8,0].map((shift,i)=>{const c=((n>>shift)&255)/255;return (c<=.04045?c/12.92:((c+.055)/1.055)**2.4)*[.2126,.7152,.0722][i]}).reduce((a,b)=>a+b,0)}
function interpolate(a,b,t){return [16,8,0].reduce((n,shift)=>n|(Math.round(((a>>shift)&255)*(1-t)+((b>>shift)&255)*t)<<shift),0)}
function outgoingContrast(start,end){const samples=Array.from({length:33},(_,i)=>luminance(interpolate(start,end??start,i/32)));const black=Math.min(...samples.map(v=>(v+.05)/.05)),white=Math.min(...samples.map(v=>1.05/(v+.05)));return Math.max(black,white)}
function wallpaperJpegSize(bytes){
 // Parse bounded JPEG segment lengths up to Start Of Scan, no full decoding.
 let i=2,size=null;
 while(i+4<=bytes.length){
  if(bytes[i++]!==255)return null;
  while(bytes[i]===255)i++;
  const marker=bytes[i++];
  if(marker===0xda)return size;
  if(marker===0xd9||marker===0||marker===0xd8||i+2>bytes.length)return null;
  const len=bytes.readUInt16BE(i);if(len<2||i+len>bytes.length)return null;
  if([0xc0,0xc1,0xc2].includes(marker)){
   if(len<8||bytes[i+2]!==8)return null;
   const h=bytes.readUInt16BE(i+3),w=bytes.readUInt16BE(i+5);
   if(w<1||h<1||w>1920||h>1920)return null;size={w,h};
  }
  i+=len;
 }
 return null;
}
function validateChatAppearance(x){
 if(x===null)return null;
 if(!x||typeof x!=='object'||Array.isArray(x)||Object.keys(x).some(k=>!FIELDS.has(k))||![5,6].includes(Object.keys(x).length)||['presetId','dim','incoming','outgoing','outgoingEnd'].some(k=>!Object.hasOwn(x,k)))throw Error('Некорректное оформление чата');
 if(x.presetId!==null&&(!WALLPAPERS.has(x.presetId)||typeof x.presetId!=='string'))throw Error('Неизвестные обои');
 if(typeof x.dim!=='number'||!Number.isFinite(x.dim)||x.dim<0||x.dim>.7)throw Error('Неверное затемнение');
 const out={presetId:x.presetId,dim:Math.round(x.dim*100)/100};
 if(x.photo!==undefined){
  if(x.presetId!==null||typeof x.photo!=='string'||x.photo.length>400*1024||!/^data:image\/jpeg;base64,\/[9]j\/[A-Za-z0-9+/]*={0,2}$/.test(x.photo))throw Error('Неверное локальное фото обоев');
  const encoded=x.photo.slice('data:image/jpeg;base64,'.length),bytes=Buffer.from(encoded,'base64');
  if(bytes.length<4||bytes.toString('base64')!==encoded||bytes[0]!==255||bytes[1]!==216||bytes[2]!==255||bytes.at(-2)!==255||bytes.at(-1)!==217||!wallpaperJpegSize(bytes))throw Error('Неверное локальное фото обоев');
  out.photo=x.photo;
 }
 for(const k of ['incoming','outgoing','outgoingEnd']){if(x[k]!==null&&(!Number.isInteger(x[k])||x[k]<0||x[k]>0xffffff))throw Error('Неверный цвет');out[k]=x[k]}
 if(out.outgoingEnd!==null&&(out.outgoing===null||outgoingContrast(out.outgoing,out.outgoingEnd)<4.5))throw Error('Градиент не обеспечивает контраст 4,5:1. Выберите более близкие по яркости цвета.');
 if(out.outgoing!==null&&out.outgoing===out.outgoingEnd)out.outgoingEnd=null;
 return out.presetId===null&&!out.photo&&!out.dim&&out.incoming===null&&out.outgoing===null?null:out;
}
function install(C,{id,fault}){
 const P=C.prototype;
 const storeName=c=>'chat-appearance-'+crypto.createHash('sha256').update(id(c.user.id)).digest('hex')+'.bin';
 async function context(c,cid){await c.restore();if(!c.user||!c.tokens)throw fault('Войдите в Nexus');const account=id(c.user.id),chat=await c.lookupChat(id(cid));if(c.user?.id!==account||chat.id!==cid||!['direct','group'].includes(chat.type)||chat.official===true)throw fault('Оформление недоступно для этого чата');return {account,name:storeName(c),chatId:chat.id}}
 async function load(c,{account,name}){const raw=await c.storage.load(name);if(raw===null)return{version:1,account,chats:{}};if(raw.version!==1||raw.account!==account||!raw.chats||typeof raw.chats!=='object'||Array.isArray(raw.chats)||Object.keys(raw.chats).length>MAX_CHAT_APPEARANCES)throw fault('Локальные настройки оформления повреждены');const chats={};for(const [key,value] of Object.entries(raw.chats)){id(key);const config=validateChatAppearance(value);if(!config)throw fault('Локальные настройки оформления повреждены');chats[key]=config}return{version:1,account,chats}}
 P.getLocalChatAppearance=function(cid){return this.serial(async()=>{
  // Preview is strictly local: do not restore/refresh tokens, load chat list,
  // download media or mark anything read. resetMemory clears chats on logout.
  if(!this.user||!this.tokens)throw fault('Войдите в Nexus');const account=id(this.user.id),chatId=id(cid),chat=this.chats.get(chatId);if(!chat||chat.id!==chatId||!['direct','group'].includes(chat.type)||chat.official===true)throw fault('Оформление недоступно для этого чата');const data=await load(this,{account,name:storeName(this)});return data.chats[chatId]??null
 })};
 P.getChatAppearance=function(cid){return this.serial(async()=>{const x=await context(this,cid),data=await load(this,x);return data.chats[x.chatId]??null})};
 P.setChatAppearance=function(cid,input){return this.serial(async()=>{const config=validateChatAppearance(input),x=await context(this,cid),data=await load(this,x);if(config===null)delete data.chats[x.chatId];else{if(!Object.hasOwn(data.chats,x.chatId)&&Object.keys(data.chats).length>=MAX_CHAT_APPEARANCES)throw fault('Лимит локальных оформлений чатов');data.chats[x.chatId]=config}if(Object.values(data.chats).reduce((n,v)=>n+(v.photo?.length??0),0)>12*1024*1024)throw fault('Лимит локальных фото обоев. Удалите старое фото.');await this.storage.write(x.name,data);return config})};
}
module.exports={install,validateChatAppearance};
