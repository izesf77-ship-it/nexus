'use strict';
const crypto=require('node:crypto');
const WALLPAPERS=new Set(['nexus','rose','sky','lavender','sunset','mint','waves','grid','snow','lines','granite','midnight']);
const MAX_CHAT_APPEARANCES=1000;
const FIELDS=new Set(['presetId','dim','incoming','outgoing','outgoingEnd']);
function luminance(n){return [16,8,0].map((shift,i)=>{const c=((n>>shift)&255)/255;return (c<=.04045?c/12.92:((c+.055)/1.055)**2.4)*[.2126,.7152,.0722][i]}).reduce((a,b)=>a+b,0)}
function interpolate(a,b,t){return [16,8,0].reduce((n,shift)=>n|(Math.round(((a>>shift)&255)*(1-t)+((b>>shift)&255)*t)<<shift),0)}
function outgoingContrast(start,end){const samples=Array.from({length:33},(_,i)=>luminance(interpolate(start,end??start,i/32)));const black=Math.min(...samples.map(v=>(v+.05)/.05)),white=Math.min(...samples.map(v=>1.05/(v+.05)));return Math.max(black,white)}
function validateChatAppearance(x){
 if(x===null)return null;
 if(!x||typeof x!=='object'||Array.isArray(x)||Object.keys(x).some(k=>!FIELDS.has(k))||Object.keys(x).length!==5)throw Error('Некорректное оформление чата');
 if(x.presetId!==null&&(!WALLPAPERS.has(x.presetId)||typeof x.presetId!=='string'))throw Error('Неизвестные обои');
 if(typeof x.dim!=='number'||!Number.isFinite(x.dim)||x.dim<0||x.dim>.7)throw Error('Неверное затемнение');
 const out={presetId:x.presetId,dim:Math.round(x.dim*100)/100};
 for(const k of ['incoming','outgoing','outgoingEnd']){if(x[k]!==null&&(!Number.isInteger(x[k])||x[k]<0||x[k]>0xffffff))throw Error('Неверный цвет');out[k]=x[k]}
 if(out.outgoingEnd!==null&&(out.outgoing===null||outgoingContrast(out.outgoing,out.outgoingEnd)<4.5))throw Error('Градиент не обеспечивает контраст 4,5:1. Выберите более близкие по яркости цвета.');
 if(out.outgoing!==null&&out.outgoing===out.outgoingEnd)out.outgoingEnd=null;
 return out.presetId===null&&!out.dim&&out.incoming===null&&out.outgoing===null?null:out;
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
 P.setChatAppearance=function(cid,input){return this.serial(async()=>{const config=validateChatAppearance(input),x=await context(this,cid),data=await load(this,x);if(config===null)delete data.chats[x.chatId];else{if(!Object.hasOwn(data.chats,x.chatId)&&Object.keys(data.chats).length>=MAX_CHAT_APPEARANCES)throw fault('Лимит локальных оформлений чатов');data.chats[x.chatId]=config}await this.storage.write(x.name,data);return config})};
}
module.exports={install,validateChatAppearance};
