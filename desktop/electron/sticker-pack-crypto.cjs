'use strict';
// Exact NXStickerPackCrypto + NXMediaCipher.sealData wire from iOS d2e48a66.
// The latter prefixes nonce to AES.GCM.combined, which already includes nonce.
const crypto=require('node:crypto');
const chacha=require('./chacha-aead.cjs');
const MAX_STICKER=512*1024,MAX_TOTAL=5*1024*1024,MAX_MANIFEST=7*1024*1024,MAX_BUNDLE=8*1024*1024;
const err=()=>new Error('Некорректный набор стикеров Nexus');
function insist(v){if(!v)throw err()}
function packID(v){insist(typeof v==='string'&&/^[a-z0-9][a-z0-9-]{7,63}$/.test(v)&&!v.startsWith('builtin-')&&v!=='custom-mine');return v}
function ownerID(v){insist(typeof v==='string'&&/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(v));return v}
function stickerID(v){insist(typeof v==='string'&&v.length>=1&&v.length<=96&&!/[\x00-\x1f\x7f]/.test(v));return v}
function label(v,required=false,max=80){if(v==null&&!required)return undefined;insist(typeof v==='string');const s=v.trim();insist(s.length<=max&&(s.length||!required)&&!/[\x00-\x1f\x7f]/.test(s));return s||undefined}
function revision(v){insist(Number.isSafeInteger(v)&&v>=1&&v<=1_000_000);return v}
function token(v){insist(typeof v==='string'&&/^[!-~]{16,128}$/.test(v));return v}
function b64(v,min,max=min){insist(typeof v==='string'&&v.length<=Math.ceil(max/3)*4);const b=Buffer.from(v,'base64');insist(b.length>=min&&b.length<=max&&b.toString('base64')===v);return b}
function dimensions(w,h){return w>=1&&h>=1&&w<=4096&&h<=4096}
function validSticker(mime,data){
 if(mime==='image/png')return data.length>=33&&data.subarray(0,8).equals(Buffer.from('89504e470d0a1a0a','hex'))&&data.readUInt32BE(8)===13&&data.subarray(12,16).toString()==='IHDR'&&dimensions(data.readUInt32BE(16),data.readUInt32BE(20));
 if(mime!=='image/jpeg'||data.length<8||data[0]!==255||data[1]!==216)return false;
 // JPEG SOF image dimensions before decoding. Reject huge tiny JPEG bombs.
 let pos=2;while(pos<data.length){if(data[pos++]!==255)return false;while(pos<data.length&&data[pos]===255)pos++;const marker=data[pos++];if(marker===217||marker===218||pos+2>data.length)return false;if(marker===1||marker>=208&&marker<=215)continue;const len=data.readUInt16BE(pos);if(len<2||pos+len>data.length)return false;if([192,193,194,195,197,198,199,201,202,203,205,206,207].includes(marker))return len>=8&&dimensions(data.readUInt16BE(pos+5),data.readUInt16BE(pos+3));pos+=len}
 return false
}
function manifest(x){insist(x&&x.v===1&&Array.isArray(x.stickers)&&x.stickers.length>=1&&x.stickers.length<=100);let total=0;const seen=new Set(),stickers=x.stickers.map(s=>{const id=stickerID(s.id),b=b64(s.data,1,MAX_STICKER);insist(!seen.has(id)&&validSticker(s.mime,b));seen.add(id);total+=b.length;insist(total<=MAX_TOTAL);b.fill(0);return{id,mime:s.mime,data:s.data}});return{v:1,id:packID(x.id),title:label(x.title,true),author:label(x.author),authorID:x.authorID==null?undefined:ownerID(x.authorID),revision:revision(x.revision),createdAt:Number.isFinite(x.createdAt)?x.createdAt:undefined,stickers,shareToken:x.shareToken==null?undefined:token(x.shareToken)}}
function ref(x){try{insist(x?.v===1&&typeof x.builtIn==='boolean'&&Array.isArray(x.stickerIDs)&&x.stickerIDs.length>=1&&x.stickerIDs.length<=100);const ids=x.stickerIDs.map(stickerID);insist(new Set(ids).size===ids.length);let id=x.builtIn?x.id:packID(x.id);if(x.builtIn)insist(/^builtin-[a-z0-9-]{1,56}$/.test(id)&&x.key==null&&x.token==null);let key,cap;if(!x.builtIn&&(x.key!=null||x.token!=null)){const b=b64(x.key,32);key=b.toString('base64');b.fill(0);cap=token(x.token)}const r={v:1,id,title:label(x.title,true),author:label(x.author),authorID:x.authorID==null?undefined:ownerID(x.authorID),revision:revision(x.revision),builtIn:x.builtIn,stickerIDs:ids,key,token:cap};insist(Buffer.byteLength(JSON.stringify(r))<=24*1024);return r}catch{return undefined}}
function refView(r){if(!r)return;return{...(r.builtIn&&r.id.startsWith('builtin-public-')&&r.stickerIDs.length===1?{publicItem:r.stickerIDs[0]}:{}),id:r.id,title:r.title,author:r.author,revision:r.revision,builtIn:r.builtIn,available:r.builtIn||!!(r.key&&r.token)}}
function accountSyncKey(seed,user){insist(Buffer.isBuffer(seed)&&seed.length===32);return Buffer.from(crypto.hkdfSync('sha256',seed,Buffer.from('nexus-sticker-sync-v1'),Buffer.from('nexus.saved-packs.v1|'+ownerID(user)),32))}
function seal(algo,key,nonce,aad,plain){insist(key.length===32&&nonce.length===12);if(algo==='chacha20-poly1305')return chacha.seal(key,nonce,Buffer.from(aad),plain);insist(algo==='aes-256-gcm');const c=crypto.createCipheriv(algo,key,nonce,{authTagLength:16});c.setAAD(Buffer.from(aad));return Buffer.concat([c.update(plain),c.final(),c.getAuthTag()])}
function open(algo,key,nonce,aad,blob){insist(key.length===32&&nonce.length===12&&blob.length>16);if(algo==='chacha20-poly1305')return chacha.open(key,nonce,Buffer.from(aad),blob);insist(algo==='aes-256-gcm');const d=crypto.createDecipheriv(algo,key,nonce,{authTagLength:16});d.setAAD(Buffer.from(aad));d.setAuthTag(blob.subarray(-16));return Buffer.concat([d.update(blob.subarray(0,-16)),d.final()])}
function sealManifest(m,k,nonce=crypto.randomBytes(12)){m=manifest(m);const b=Buffer.from(JSON.stringify(m));try{insist(b.length<=MAX_MANIFEST);return Buffer.concat([nonce,nonce,seal('aes-256-gcm',k,nonce,'nexus-sticker-bundle-v1|'+m.id,b)])}finally{b.fill(0)}}
function openManifest(blob,k,id){packID(id);insist(Buffer.isBuffer(blob)&&blob.length>40&&blob.length<=MAX_BUNDLE&&blob.subarray(0,12).equals(blob.subarray(12,24)));const p=open('aes-256-gcm',k,blob.subarray(12,24),'nexus-sticker-bundle-v1|'+id,blob.subarray(24));try{insist(p.length<=MAX_MANIFEST);const m=manifest(JSON.parse(p.toString('utf8')));insist(m.id===id);return m}finally{p.fill(0)}}
function wrapPackKey(k,account,user,id,nonce=crypto.randomBytes(12)){insist(k.length===32);return Buffer.concat([nonce,seal('chacha20-poly1305',account,nonce,'nexus-pack-key-v1|'+ownerID(user)+'|'+packID(id),k)])}
function unwrapPackKey(w,account,user,id){insist(w.length===60);const k=open('chacha20-poly1305',account,w.subarray(0,12),'nexus-pack-key-v1|'+ownerID(user)+'|'+packID(id),w.subarray(12));insist(k.length===32);return k}
module.exports={validSticker,MAX_BUNDLE,MAX_STICKER,MAX_TOTAL,packID,ownerID,stickerID,label,token,revision,b64,manifest,ref,refView,accountSyncKey,sealManifest,openManifest,wrapPackKey,unwrapPackKey};
