'use strict';
// Local UI lock. This does not replace Windows account protection, the
// account recovery key, or content encryption. No secrets go to the server.
const {randomBytes,timingSafeEqual,scrypt}=require('node:crypto');
const derive=require('node:util').promisify(scrypt);
const name='desktop-screen-lock.v1';
const digest=(pin,salt)=>derive(pin,Buffer.from(salt,'hex'),32,{N:32768,r:8,p:1,maxmem:64*1024*1024});
async function createScreenLock(storage,changed,now=Date.now){
 let record=await storage.load(name);
 if(record!==null&&(!record||typeof record!=='object'||
   typeof record.salt!=='string'||!/^[0-9a-f]{32}$/.test(record.salt)||
   typeof record.hash!=='string'||!/^[0-9a-f]{64}$/.test(record.hash)||
   !Number.isSafeInteger(record.attempts)||record.attempts<0||
   !Number.isSafeInteger(record.until)||record.until<0))throw Error('Повреждены настройки блокировки');
 let locked=!!record,busy=false,generation=0;
 function status(){return {enabled:!!record,locked,wait:Math.max(0,Math.ceil(((record?.until??0)-now())/1000))}}
 function lock(){
  generation++;
  if(!locked&&record){locked=true;changed(status())}
  return status()
 }
 async function perform(action,pin){
  if(action==='status')return status();
  if(action==='lock')return lock();
  if(busy||!['enable','disable','unlock'].includes(action)||
      typeof pin!=='string'||!/^[0-9]{6}$/.test(pin)||
      (action==='enable')===!!record||locked!==(action==='unlock'))throw Error('Недоступная операция');
  if(status().wait)return status();
  busy=true;
  const start=generation;
  try{
   if(action==='enable'){
    const salt=randomBytes(16).toString('hex');
    const hash=(await digest(pin,salt)).toString('hex');
    const next={salt,hash,attempts:0,until:0};
    await storage.write(name,next);
    record=next;
    locked=start!==generation;
   }else{
    // Debit before verification, so exiting midway cannot reset the counter.
    const attempts=Math.min(12,record.attempts+1);
    const until=attempts<3?0:now()+Math.min(300000,5000*2**(attempts-3));
    const next={...record,attempts,until};
    await storage.write(name,next);
    record=next;
    const hash=await digest(pin,next.salt);
    if(!timingSafeEqual(hash,Buffer.from(next.hash,'hex'))||generation!==start)return status();
    if(action==='disable'){
     await storage.remove(name);
     record=null;
     locked=false;
    }else{
     const reset={...record,attempts:0,until:0};
     await storage.write(name,reset);
     record=reset;
     if(generation===start)locked=false;
    }
   }
   changed(status());
   return status()
  }finally{busy=false}
 }
 return {status,perform,lock};
}
module.exports={createScreenLock};
