'use strict';
// Like iOS MediaGalleryView: a chat-scoped view of already authenticated,
// decrypted media metadata. It is not a server media-index API, and it never
// attempts to reconstruct or replay old MLS ciphertext. No media key leaves
// the main process; explicit viewing uses downloadAttachment(chatId,messageId).
function install(C,{id,fault,publicMessage}){const P=C.prototype;const allowed=new Set(['all','photo','video','files']);
P.listSharedMedia=function(cid,options={}){return this.serial(async()=>{await this.restore();if(!this.user||!this.ready||!this.cache)throw fault('Медиа этой переписки недоступны на устройстве');id(cid);const filter=options?.filter??'all',before=options?.before??Number.MAX_SAFE_INTEGER,limit=options?.limit??50;if(!allowed.has(filter)||!Number.isSafeInteger(before)||before<=0||!Number.isInteger(limit)||limit<1||limit>100)throw fault('Некорректный фильтр медиа');const chat=await this.lookupChat(cid);if(chat.official||chat.type==='system')return{items:[],nextBefore:null,hasMore:false,availableCount:0};await this.sync(chat);const g=this.cache.groups[cid];if(!g||g.blocked||g.dirty)throw fault('Медиа этой переписки ещё не подтверждены MLS');const matches=kind=>filter==='all'||filter==='photo'&&kind==='photo'||filter==='video'&&['video','video_note'].includes(kind)||filter==='files'&&['document','audio'].includes(kind);const known=g.items.filter(i=>i.chatId===cid&&i.status==='sent'&&!i.deletedAt&&i._media&&Number.isSafeInteger(i.seq)&&i.seq>0&&matches(i._media.kind)).sort((a,b)=>b.seq-a.seq);const page=known.filter(i=>i.seq<before);const items=page.slice(0,limit).map(i=>publicMessage(i,chat));return{items,nextBefore:items.length?items.at(-1).seq:null,hasMore:page.length>limit,availableCount:known.length};});};
}
module.exports={install};
