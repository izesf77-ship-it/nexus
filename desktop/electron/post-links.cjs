'use strict';
// Strict URI, bounded ephemeral queue. Neither parsing nor taking a link performs
// a request, opens a path/URL, or mutates a Feed post. API retrieval is separate.
function parsePostLink(value){
 if(typeof value!=='string'||value.length!==39)return null;
 const match=/^nexus:\/\/post\/([0-7][0-9A-HJKMNP-TV-Z]{25})$/.exec(value);
 return match?match[1]:null;
}
function createPostLinks({now=Date.now,ttl=10*60*1000}={}){
 const pending=[];
 function expire(){const t=now();while(pending.length&&pending[0].at+ttl<=t)pending.shift()}
 function accept(uri){expire();const id=parsePostLink(uri);if(!id||pending.some(x=>x.id===id)||pending.length>=5)return false;pending.push({id,at:now()});return true}
 function acceptArgs(argv){if(!Array.isArray(argv)||argv.length>128)return false;let any=false;for(const arg of argv)any=accept(arg)||any;return any}
 return Object.freeze({accept,acceptArgs,take(){expire();return pending.shift()?.id??null},clear(){pending.length=0}})
}
module.exports={parsePostLink,createPostLinks};
