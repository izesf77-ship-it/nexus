'use strict';
const {ref:validateStickerRef}=require('./sticker-pack-crypto.cjs');
const {sameCached}=require('./message-binding.cjs');
function install(C,{id,fault,media,publicMessage}){const P=C.prototype;
function wrap(fn){return function(...args){return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');return fn.call(this,...args);});};}
function sourceMessage(c,chat,mid){id(mid);const g=c.cache?.groups?.[chat.id];const item=g?.items?.find(i=>i.id===mid);if(!item||item.chatId!==chat.id||item.status!=='sent'||item.deletedAt||g.blocked||g.dirty)throw fault('Источник сообщения недоступен или не подтверждён MLS');return item;}
// Caller supplies only selected source/destination IDs. Forward labels are
// derived locally from the selected source chat and sent inside MLS only.
P.forwardMessage=wrap(async function(x){const source=await this.lookupChat(id(x.sourceChatId));const target=await this.lookupChat(id(x.targetChatId));if(source.official||source.type==='system'||target.official||target.type==='system')throw fault('Служебное уведомление нельзя переслать в приватный чат');await this.sync(source);const item=sourceMessage(this,source,x.messageId);if(!Number.isSafeInteger(item.seq)||item.seq<1||item.seq===Number.MAX_SAFE_INTEGER)throw fault('Исходное сообщение не подтверждено');const page=await this.request('GET',`/v1/chats/${source.id}/messages?before_seq=${item.seq+1}&limit=1`);if(!Array.isArray(page?.messages)||page.messages.length!==1||page.messages[0].deleted_at||!sameCached(item,page.messages[0]))throw fault('Вложение или сообщение источника изменилось; обновите переписку');let label=String(source.title||source.peer?.display_name||source.peer?.username||'Чат').trim();while(Buffer.byteLength(label)>512)label=label.slice(0,-1);if(item._media){const w=media.parseWire(item._media);const cipher=await this.requestBytes('GET','/v1/attachments/'+id(w.attachment),undefined);const plain=media.decodeNXMF(cipher,w);try{// The capability may intentionally accompany the forwarded sticker, but
// the source attachment's id/key/nonce/hash must never cross the chat boundary.
// No renderer supplied key/token/reference is accepted. Re-validate the
// authenticated source cache entry, not a local pack lookup by matching ID.
const ref=x.includeStickerPack===true&&w.kind==='sticker'?validateStickerRef(item._stickerPack):undefined;
const stickerPack=ref&&(ref.builtIn?require('./sticker-packs.cjs').catalog().some(p=>p.id===ref.id&&ref.stickerIDs.every(i=>p.items.some(s=>s.id===i))):!!(ref.key&&ref.token))?ref:undefined;
return await this.sendAttachmentInternal(target.id,{bytes:plain,name:w.name,mime:w.mime,kind:w.kind,caption:item.text,duration:w.duration,width:w.width,height:w.height,waveform:w.waveform,forwardedFrom:label},stickerPack);}finally{plain.fill(0);cipher.fill(0);}}return this.sendMessageInternal(target.id,item.text,{forwardedFrom:label});});
// Older rows may still exist on the server after the local plaintext cache was
// trimmed. Never replay an already consumed MLS ratchet or invent plaintext.
P.loadOlder=wrap(async function(cid,before,limit=50){if(!Number.isSafeInteger(before)||before<=1||!Number.isInteger(limit)||limit<1||limit>100)throw fault('Некорректная страница истории');const chat=await this.lookupChat(cid);const page=await this.request('GET',`/v1/chats/${chat.id}/messages?before_seq=${before}&limit=${limit}`);if(!Array.isArray(page?.messages)||page.messages.length>limit)throw fault('Некорректная история');const seen=new Set(),messages=[],g=this.cache?.groups?.[cid];let min=before;for(const row of page.messages){id(row.message_id);if(row.chat_id!==cid||!Number.isSafeInteger(row.chat_seq)||row.chat_seq<=0||row.chat_seq>=before||seen.has(row.chat_seq))throw fault('Нарушена последовательность истории');seen.add(row.chat_seq);min=Math.min(min,row.chat_seq);if(row.type==='mls_commit'||row.type==='mls_proposal'||require('./call-control.cjs').controlRow(g??{},row))continue;if(chat.saved===true){const note=this.savedRow(chat,row);if(note)messages.push(publicMessage(note,chat));continue;}const cached=g?.items?.find(i=>sameCached(i,row)&&i.deletedAt===(row.deleted_at??undefined));let message;if(row.deleted_at)message=this.messageView(row,chat,'Сообщение удалено','sent');else if(cached)message=cached;else if(chat.type==='system'&&row.sender_id==='00000000000000000000000000'&&row.type==='system_event')message=this.messageView(row,chat,'[Серверное уведомление, не E2EE] '+String(row.payload?.title??'')+'\n'+String(row.payload?.body??''),'encrypted');else message=this.messageView(row,chat,'Зашифровано · недоступно на этом устройстве','encrypted');messages.push(publicMessage(message,chat));}messages.sort((a,b)=>a.seq-b.seq);return{messages,hasMore:page.has_more===true&&min<before,nextBefore:min<before?min:null};});
function organizerName(c,owner){
 if(id(owner)!==c.user.id)throw fault('Сменился аккаунт');
 return 'organizer-'+owner+'.bin';
}
const bookKey='local/organizer/v1';
P.getOrganizer=wrap(async function(owner){
 const legacy=organizerName(this,owner);
 const drafts=await this.storage.load(draftsName(this));
 return drafts?.[bookKey]??(await this.storage.load(legacy))??'';
});
P.outgoingTimer=wrap(async function(owner,cid,days){
 organizerName(this,owner);
 const path='/v1/chats/'+id(cid)+'/outgoing-timer';
 const allowed=[0,1,7,30];
 if(days!==undefined&&!allowed.includes(days))throw fault('Неверный срок');
 const data=days===undefined?await this.request('GET',path):await this.request('PUT',path,{days});
 if(!allowed.includes(data?.days)||(days!==undefined&&data.days!==days))throw fault('Не удалось подтвердить таймер');
 return data.days;
});
P.syncOrganizer=wrap(async function(owner){
 const legacy=organizerName(this,owner),name=draftsName(this);
 const drafts=(await this.storage.load(name))??{};
 const raw=drafts[bookKey]??(await this.storage.load(legacy));
 const book=raw?JSON.parse(raw):{folders:[],items:[],delay:false};
 const result=await require('./workspace.cjs').exchange(this,owner,book,drafts);
 // A single atomic encrypted write commits the merge base and all drafts.
 await this.storage.write(name,{...result.drafts,[bookKey]:result.raw});
 await this.storage.remove(legacy).catch(()=>{});
 return result.raw;
});
P.saveOrganizer=wrap(async function(owner,text){
 if(typeof text!=='string'||!text||Buffer.byteLength(text)>2000000)throw fault('Проверьте размер заметок');
 const legacy=organizerName(this,owner),name=draftsName(this);
 const drafts=(await this.storage.load(name))??{};
 await this.storage.write(name,{...drafts,[bookKey]:text});
 await this.storage.remove(legacy).catch(()=>{});
 return true;
});
P.sendScheduled=wrap(async function(owner,cid,body,replyTo){
 organizerName(this,owner);
 return this.sendMessageInternal(id(cid),body,{replyTo});
});
function draftsName(c){return 'drafts-'+id(c.user.id)+'.bin';}
async function draftChat(c,cid){id(cid);if(!c.chats.has(cid))await c.lookupChat(cid);const chat=c.chats.get(cid);if(!chat||chat.type==='system'||chat.official)throw fault('Черновик недоступен');}
P.getDraft=wrap(async function(cid){await draftChat(this,cid);const all=await this.storage.load(draftsName(this));const v=all?.[cid];return typeof v==='string'&&Buffer.byteLength(v)<=16000?v:'';});
P.saveDraft=wrap(async function(cid,text){await draftChat(this,cid);if(typeof text!=='string'||Buffer.byteLength(text)>16000)throw fault('Черновик слишком большой');const name=draftsName(this),all=await this.storage.load(name)??{};if(text)all[cid]=text;else delete all[cid];if(Object.keys(all).filter(k=>k!==bookKey).length>1000)throw fault('Слишком много черновиков');await this.storage.write(name,all);return true;});
}
module.exports={install};
