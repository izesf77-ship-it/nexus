'use strict';
function parseProfileLink(value){
 if(typeof value!=='string'||value.length>150||/[\x00-\x20\x7f]/.test(value))return null;
 const m=/^(?:nexus:\/\/u\/|https:\/\/nexus\.valhalla\.zoomix-one\.ru\/u\/)([a-z0-9_]{3,32})$/i.exec(value);
 return m&&m[0]===value?m[1].toLowerCase():null;
}
function createProfileLinks(){
 const queue=[];
 function accept(value){const username=parseProfileLink(value);if(!username||queue.includes(username)||queue.length>=5)return false;queue.push(username);return true;}
 return {accept,acceptArgs(args){if(Array.isArray(args))for(const arg of args.slice(0,128))accept(arg)},take(){return queue.shift()??null},clear(){queue.length=0}};
}
function install(C,{id,fault,userDTO}){
 C.prototype.lookupProfileLink=function(username){return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');if(typeof username!=='string'||/[^a-z0-9_]/.test(username)||username.length<3||username.length>32)throw fault('Некорректная ссылка пользователя');
 // The lookup response is public. Re-fetch authenticated by returned ID and compare username/ID before displaying the badge.
 const hit=await this.request('GET','/v1/lookup/username/'+username,undefined,false),uid=id(hit?.id);
 const p=userDTO(await this.request('GET','/v1/users/'+uid));if(p.id!==uid||p.username.toLowerCase()!==username)throw fault('Профиль по ссылке изменился');return p;
 })};
}
module.exports={install,parseProfileLink,createProfileLinks};
