'use strict';
// NXMF v1 wire (ios/Nexus/Core/MediaCipher.swift), not Rust POC v2.
const crypto=require('node:crypto');
const CHUNK=1<<20, UPLOAD_CHUNK=4<<20, MAX=32<<20, HEADER=13, MAGIC=Buffer.from('NXMF');
const KINDS=Object.freeze({photo:'image',sticker:'image',video:'video',video_note:'video',voice:'voice',audio:'audio',document:'document'});
function assert(v,msg='Некорректный медиа-контейнер Nexus'){if(!v)throw Error(msg);}
function b64(s,length){assert(typeof s==='string'&&s.length===Math.ceil(length/3)*4);const b=Buffer.from(s,'base64');assert(b.length===length&&b.toString('base64')===s);return b;}
function mediaId(v){assert(typeof v==='string'&&/^[A-Za-z0-9_-]{1,128}$/.test(v));return v;}
function nonce(prefix,i){const n=Buffer.alloc(12);prefix.copy(n,0);n.writeBigUInt64BE(BigInt(i),4);return n;}
function name(v){assert(typeof v==='string');return v.replace(/[\\/\x00-\x1f\x7f]/g,'_').trim().slice(0,255)||'file';}
function mime(v){assert(typeof v==='string'&&/^[a-zA-Z0-9.+-]{1,80}\/[a-zA-Z0-9.+-]{1,120}$/.test(v),'Некорректный тип файла');return v.toLowerCase();}
function bytes(v){assert(Buffer.isBuffer(v)||v instanceof Uint8Array);const b=Buffer.from(v);assert(b.length>0&&b.length<=MAX,'Максимум 32 МБ для одного файла');return b;}
function encodeNXMF(input,id,key=crypto.randomBytes(32),prefix=crypto.randomBytes(4)){const plain=bytes(input);try{id=mediaId(id);assert(Buffer.isBuffer(key)&&key.length===32&&Buffer.isBuffer(prefix)&&prefix.length===4);const count=Math.ceil(plain.length/CHUNK),head=Buffer.alloc(HEADER);MAGIC.copy(head);head[4]=1;head.writeUInt32BE(CHUNK,5);head.writeUInt32BE(count,9);const output=[head],aad=Buffer.from('nexus-media-v1|'+id);for(let i=0;i<count;i++){const n=nonce(prefix,i),c=crypto.createCipheriv('aes-256-gcm',key,n,{authTagLength:16});c.setAAD(aad);const sealed=Buffer.concat([n,c.update(plain.subarray(i*CHUNK,(i+1)*CHUNK)),c.final(),c.getAuthTag()]);const l=Buffer.alloc(4);l.writeUInt32BE(sealed.length);output.push(l,sealed);}const cipher=Buffer.concat(output);return{cipher,key,prefix,sha256:crypto.createHash('sha256').update(cipher).digest(),size:plain.length};}finally{plain.fill(0);}}
function parseWire(w){assert(w&&typeof w==='object'&&Object.hasOwn(KINDS,w.kind));assert(Number.isSafeInteger(w.size)&&w.size>0&&w.size<=MAX,'Файл превышает лимит');const out={id:mediaId(w.id),attachment:mediaId(w.attachment),kind:w.kind,name:name(w.name),mime:mime(w.mime),size:w.size,key:b64(w.key,32).toString('base64'),nonce:b64(w.nonce,4).toString('base64'),sha256:b64(w.sha256,32).toString('base64')};if(Number.isFinite(w.duration)&&w.duration>=0&&w.duration<=24*3600)out.duration=w.duration;if(Number.isInteger(w.width)&&w.width>0&&w.width<=16384)out.width=w.width;if(Number.isInteger(w.height)&&w.height>0&&w.height<=16384)out.height=w.height;if(Array.isArray(w.waveform)&&w.waveform.length<=512&&w.waveform.every(n=>Number.isInteger(n)&&n>=0&&n<=256))out.waveform=w.waveform;return out;}
function mediaView(w){if(!w)return undefined;const {id,attachment,kind,name,mime,size,duration,width,height,waveform}=w;return{id,attachmentId:attachment,kind,name,mime,size,duration,width,height,waveform};}
function decodeNXMF(cipher,w){w=parseWire(w);assert(Buffer.isBuffer(cipher)&&cipher.length>=HEADER&&cipher.length<=MAX+4096,'Размер медиа-контейнера не совпадает');assert(crypto.timingSafeEqual(crypto.createHash('sha256').update(cipher).digest(),b64(w.sha256,32)),'Хеш вложения не совпадает');assert(cipher.subarray(0,4).equals(MAGIC)&&cipher[4]===1);const chunk=cipher.readUInt32BE(5),count=cipher.readUInt32BE(9);
  // The v1 format has a 13-byte header and each block adds its length
  // (4), nonce (12), and tag (16). Older mobile descriptors used the
  // upload receipt length. Require an exact size match for either format.
  const plainSize=cipher.length-HEADER-count*(4+12+16);
  assert(chunk>=65536&&chunk<=8*CHUNK&&plainSize>0&&plainSize<=MAX);
  assert(count===Math.ceil(plainSize/chunk));
  assert(w.size===plainSize||w.size===cipher.length);
  const key=b64(w.key,32),prefix=b64(w.nonce,4),aad=Buffer.from('nexus-media-v1|'+w.id),out=[];let offset=HEADER,total=0;try{for(let i=0;i<count;i++){assert(offset+4<=cipher.length);const len=cipher.readUInt32BE(offset);offset+=4;assert(len===Math.min(chunk,plainSize-total)+28&&offset+len<=cipher.length);const n=nonce(prefix,i),frame=cipher.subarray(offset,offset+len);assert(crypto.timingSafeEqual(n,frame.subarray(0,12)));const d=crypto.createDecipheriv('aes-256-gcm',key,n,{authTagLength:16});d.setAAD(aad);d.setAuthTag(frame.subarray(-16));const b=Buffer.concat([d.update(frame.subarray(12,-16)),d.final()]);out.push(b);total+=b.length;offset+=len;}assert(offset===cipher.length&&total===plainSize,'Обрыв или лишние данные');return Buffer.concat(out);}finally{key.fill(0);for(const b of out)b.fill(0);}}
module.exports={encodeNXMF,decodeNXMF,parseWire,mediaView,KINDS,MAX,UPLOAD_CHUNK,name,mime,bytes};
