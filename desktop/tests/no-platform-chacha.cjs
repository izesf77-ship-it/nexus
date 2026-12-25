'use strict';
// Reproduce the Windows Electron error in ordinary Node test runs. Refuse all
// use of the missing native cipher but leave existing AES-GCM tests untouched.
const crypto=require('node:crypto');
const {before,after}=require('node:test');
module.exports=function noPlatformChaCha(){
 const original=new Map();
 before(()=>{
  for(const name of ['createCipheriv','createDecipheriv']){
   original.set(name,crypto[name]);
   crypto[name]=function(algo,...args){
    if(algo==='chacha20-poly1305')throw Object.assign(new Error('Unknown cipher'),{code:'ERR_CRYPTO_UNKNOWN_CIPHER'});
    return original.get(name).call(this,algo,...args);
   };
  }
 });
 after(()=>{for(const [name,fn] of original)crypto[name]=fn});
};
