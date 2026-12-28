'use strict';
// Preflight before invoking Chromium's image codecs. The only wire animation
// in the official catalog is self-contained WebP, never a remote URL or script.
const zlib=require('node:zlib');
const sha=bytes=>require('node:crypto').createHash('sha256').update(bytes).digest('hex');
const MAX=512*1024;
function check(value){if(!value)throw Error('Повреждённый или слишком большой стикер')}
function dimensions(w,h,limit){check(w>0&&h>0&&w<=limit&&h<=limit&&w*h<=limit*limit)}
function png(bytes,limit=512){
 check(bytes.subarray(0,8).equals(Buffer.from('89504e470d0a1a0a','hex')));
 let w,h,depth,channels,pos=8,count=0;
 const compressed=[];
 while(pos+12<=bytes.length){
  const n=bytes.readUInt32BE(pos),name=bytes.toString('latin1',pos+4,pos+8),end=pos+8+n;
  check(++count<=2048&&end+4<=bytes.length&&zlib.crc32(bytes.subarray(pos+4,end))===bytes.readUInt32BE(end));
  const data=bytes.subarray(pos+8,end);
  if(name==='IHDR'){
   check(pos===8&&n===13);
   w=data.readUInt32BE(0);h=data.readUInt32BE(4);dimensions(w,h,limit);
   depth=data[8];channels=({0:1,2:3,3:1,4:2,6:4})[data[9]];
   check(channels&&[1,2,4,8,16].includes(depth)&&data[10]===0&&data[11]===0&&data[12]===0);
  }else if(name==='IDAT'){check(w);compressed.push(data)}
  else if(name==='IEND'){
   check(n===0&&end+4===bytes.length&&w&&compressed.length);
   const stride=1+Math.ceil(w*depth*channels/8),length=h*stride;
   check(length<=32*1024*1024);
   const raw=zlib.inflateSync(Buffer.concat(compressed),{maxOutputLength:length});
   check(raw.length===length);
   for(let p=0;p<length;p+=stride)check(raw[p]<=4);
   return {width:w,height:h,animated:false};
  }else check(w&&!['acTL','fcTL','fdAT','iCCP','iTXt','zTXt'].includes(name));
  pos=end+4;
 }
 check(false)
}
function chunk(bytes,p){
 check(p+8<=bytes.length);
 const size=bytes.readUInt32LE(p+4),start=p+8,end=start+size,next=end+(size&1);
 check(next<=bytes.length);
 return {name:bytes.toString('latin1',p,p+4),data:bytes.subarray(start,end),next};
}
function webpFrame(name,data){
 if(name==='VP8L'){
  check(data.length>=5&&data[0]===47);
  const header=data.readUInt32LE(1);
  check((header>>>29)===0);
  return [1+(header&16383),1+((header>>>14)&16383)];
 }
 check(name==='VP8 '&&data.length>=10&&data[3]===157&&data[4]===1&&data[5]===42);
 return [data.readUInt16LE(6)&16383,data.readUInt16LE(8)&16383];
}
function webp(bytes,limit=512){
 check(bytes.toString('latin1',0,4)==='RIFF'&&bytes.toString('latin1',8,12)==='WEBP'&&bytes.readUInt32LE(4)===bytes.length-8);
 let w,h,anim=false,header=false,still=false,frames=0,duration=0;
 for(let p=12;p<bytes.length;){
  const {name,data:b,next}=chunk(bytes,p);
  if(name==='VP8X'){
   check(p===12&&b.length===10);
   w=b.readUIntLE(4,3)+1;h=b.readUIntLE(7,3)+1;anim=!!(b[0]&2);
   dimensions(w,h,anim?512:limit);
  }else if(name==='ANIM'){
   check(anim&&!header&&b.length===6);header=true;
  }else if(name==='ANMF'){
   check(header&&b.length>=24&&++frames<=120);
   const width=b.readUIntLE(6,3)+1,height=b.readUIntLE(9,3)+1,time=b.readUIntLE(12,3);
   duration+=time;
   check(time>=10&&duration<=6000&&b.readUIntLE(0,3)*2+width<=w&&b.readUIntLE(3,3)*2+height<=h);
   let inner=chunk(b,16);if(inner.name==='ALPH')inner=chunk(b,inner.next);
   const [fw,fh]=webpFrame(inner.name,inner.data);check(inner.next===b.length&&fw===width&&fh===height);
  }else if(name==='VP8 '||name==='VP8L'){
   check(!anim&&!still);still=true;
   const [fw,fh]=webpFrame(name,b);
   if(w)check(w===fw&&h===fh);
   w=fw;h=fh;dimensions(w,h,limit);
  }else check(name==='ALPH'&&!anim&&!still);
  p=next;
 }
 check(anim?frames>=2:still);
 return {width:w,height:h,animated:anim,frames,duration};
}
function gif(bytes){
 check(bytes.length>=14&&/^GIF8[79]a$/.test(bytes.toString('latin1',0,6)));
 const w=bytes.readUInt16LE(6),h=bytes.readUInt16LE(8);
 dimensions(w,h,512);
 const table=flag=>flag&128?3*(2<<(flag&7)):0;
 let p=13+table(bytes[10]),time=100,frames=0,duration=0;
 function subBlocks(){
  while(p<bytes.length){const size=bytes[p++];if(!size)return;p+=size}
  check(false);
 }
 while(p<bytes.length){
  const marker=bytes[p++];
  if(marker===0x3b){check(frames&&p===bytes.length);return {width:w,height:h,animated:frames>1,frames,duration}}
  if(marker===0x21){
   const label=bytes[p++];check([0xf9,0xfe,0xff].includes(label));
   if(label===0xf9){check(bytes[p]===4&&p+6<=bytes.length&&bytes[p+5]===0);time=bytes.readUInt16LE(p+2)*10||100}
   subBlocks();continue;
  }
  check(marker===0x2c&&p+9<=bytes.length&&++frames<=120);
  const fw=bytes.readUInt16LE(p+4),fh=bytes.readUInt16LE(p+6);
  duration+=time;time=100;
  check(duration<=6000&&fw&&fh&&bytes.readUInt16LE(p)+fw<=w&&bytes.readUInt16LE(p+2)+fh<=h);
  p+=9+table(bytes[p+8]);check(bytes[p]>=2&&bytes[p]<=8);p++;subBlocks();
 }
 check(false);
}
function inspect(bytes,mime,{local=false}={}){
 check(Buffer.isBuffer(bytes)&&bytes.length>0&&bytes.length<=(local?4*1024*1024:MAX));
 const limit=local?4096:512;
 if(mime==='image/png')return png(bytes,limit);
 if(mime==='image/webp')return webp(bytes,limit);
 if(mime==='image/gif')return gif(bytes);
 if(mime==='image/jpeg'){
  check(require('./sticker-pack-crypto.cjs').validSticker(mime,bytes));
  return {animated:false};
 }
 check(false);
}
module.exports={sha,inspect,png,webp,gif};
