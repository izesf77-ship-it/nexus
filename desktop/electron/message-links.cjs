'use strict';
// URLs in authenticated plaintext are inert until a deliberate click and OS
// confirmation. The renderer cannot navigate or automatically fetch links.
function validateLink(value){
 if(typeof value!=='string'||value.length>2048||/[\x00-\x20\x7f]/.test(value))throw Error('Некорректная ссылка');
 const u=new URL(value);if(!['http:','https:'].includes(u.protocol)||!u.hostname||u.username||u.password)throw Error('Поддерживаются только обычные HTTP(S) ссылки без учётных данных');
 return u.href;
}
function hasLink(value){
 if(typeof value!=='string')return false;
 for(const m of value.matchAll(/https?:\/\/[^\s<>\[\]"]+/gi)){try{validateLink(m[0].replace(/[.,!?;:)]+$/,''));return true}catch{}}
 return false;
}
module.exports={validateLink,hasLink};
