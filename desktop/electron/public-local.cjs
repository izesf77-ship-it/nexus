'use strict';
const crypto=require('node:crypto');
function install(C,{id,fault,media,userDTO}){const P=C.prototype;
function wrap(fn){return function(...args){return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');return fn.call(this,...args);});};}
// Deliberately mirrors backend public media sniffing (JPEG, PNG, MP4/MOV).
function sniff(b){if(b.length>=3&&b.subarray(0,3).equals(Buffer.from('ffd8ff','hex')))return 'image/jpeg';if(b.length>=8&&b.subarray(0,8).equals(Buffer.from('89504e470d0a1a0a','hex')))return 'image/png';if(b.length>=12&&b.subarray(4,8).toString()==='ftyp'&&['isom','iso2','mp41','mp42','avc1','M4V ','qt  '].includes(b.subarray(8,12).toString()))return 'video/mp4';return null;}
P.sniffPublicMedia=sniff;
async function publicBytes(c,mid,max,imagesOnly){id(mid);let r;try{r=await c.fetch(c.base+'/v1/feed/media/'+mid,{method:'GET',redirect:'error',credentials:'omit',headers:{Accept:imagesOnly?'image/jpeg,image/png':'image/jpeg,image/png,video/mp4'},signal:AbortSignal.timeout(60000)});}catch{throw fault('Публичное медиа недоступно');}if(!r.ok||Number(r.headers.get('content-length'))>max)throw fault('Публичное медиа недоступно или слишком велико');const chunks=[];let total=0;for await(const chunk of r.body??[]){total+=chunk.byteLength;if(total>max)throw fault('Публичное медиа слишком велико');chunks.push(Buffer.from(chunk));}const bytes=Buffer.concat(chunks,total),mime=sniff(bytes);if(!mime||imagesOnly&&!mime.startsWith('image/')||r.headers.get('content-type')?.split(';')[0]!==mime)throw fault('Неподдерживаемый тип публичного медиа');return{mime,bytes:new Uint8Array(bytes)};}
P.getAvatar=wrap(async function(uid){const u=userDTO(await this.request('GET','/v1/users/'+id(uid)));if(u.id!==uid)throw fault('Другой профиль');if(!u.avatarUrl)return null;return publicBytes(this,u.avatarUrl.split('/').at(-1),4<<20,true);});
P.getFeedMedia=wrap(async function(mid){return publicBytes(this,mid,media.MAX,false);});
// Private local sticker library. Never stores original photos or sticker pixels
// as plaintext. Each image in a separately OS-encrypted record, metadata also
// encrypted. Account-scoped random UUID IDs and bounded storage.
const STICKER_LIMIT=2<<20,TOTAL=10<<20,MAX_COUNT=50;
const sid=v=>{if(typeof v!=='string'||!/^([a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12})$/.test(v))throw fault('Неверный ID стикера');return v;};
const stickerIndex=c=>'stickers-'+id(c.user.id)+'.bin';const stickerFile=(c,x)=>'sticker-'+id(c.user.id)+'-'+sid(x)+'.bin';
async function stickers(c){const list=await c.storage.load(stickerIndex(c))??[];if(!Array.isArray(list)||list.length>MAX_COUNT||list.some(s=>!s||sid(s.id)!==s.id||!Number.isSafeInteger(s.size)||s.size<1||s.size>STICKER_LIMIT))throw fault('Локальные стикеры повреждены');return list;}
P.listStickers=wrap(async function(){return stickers(this);});
P.importSticker=wrap(async function(x){const b=media.bytes(x?.bytes);try{const mime=sniff(b);if(!['image/jpeg','image/png'].includes(mime)||x.mime!==mime||b.length>STICKER_LIMIT)throw fault('Стикер — JPEG/PNG размером до 2 МБ');const list=await stickers(this);if(list.length>=MAX_COUNT||list.reduce((a,s)=>a+s.size,0)+b.length>TOTAL)throw fault('Лимит локальных стикеров');const s={id:crypto.randomUUID(),name:media.name(x.name),mime,size:b.length,addedAt:new Date().toISOString()};await this.storage.write(stickerFile(this,s.id),{bytes:b.toString('base64')});try{await this.storage.write(stickerIndex(this),[s,...list]);}catch(e){await this.storage.remove(stickerFile(this,s.id)).catch(()=>{});throw e;}return s;}finally{b.fill(0);}});
P.getSticker=wrap(async function(x){const list=await stickers(this),s=list.find(v=>v.id===sid(x));if(!s)throw fault('Стикер не найден');const r=await this.storage.load(stickerFile(this,s.id)),b=Buffer.from(r?.bytes??'','base64');if(b.length!==s.size||sniff(b)!==s.mime)throw fault('Стикер повреждён');const result={name:s.name,mime:s.mime,bytes:new Uint8Array(b)};b.fill(0);return result;});
P.removeSticker=wrap(async function(x){const list=await stickers(this),s=list.find(v=>v.id===sid(x));if(!s)return false;await this.storage.write(stickerIndex(this),list.filter(v=>v.id!==s.id));await this.storage.remove(stickerFile(this,s.id));return true;});
}
module.exports={install};
