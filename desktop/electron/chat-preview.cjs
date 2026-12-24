'use strict';
// Read-only preview: no restore (may use network), sync, receipt, download,
// mutation, or MLS operation. Only known current-account chat and confirmed
// plaintext from its local cache. No stale secret from a blocked/dirty group.
function install(C,{id,fault}) {
  C.prototype.previewChat=function(cid) {
    return this.serial(async()=>{
      id(cid);
      if(!this.user||!this.ready||!this.cache)throw fault('Локальная история недоступна');
      const chat=this.chats.get(cid);
      if(!chat)throw fault('Чат недоступен');
      const g=this.cache.groups[cid];
      if(chat.type==='system'||chat.official||!g||g.dirty||g.blocked)return{messages:[]};
      const messages=g.items.filter(i=>i.chatId===cid&&i.status==='sent'&&!i.deletedAt&&Number.isSafeInteger(i.seq)&&i.seq>0)
        .sort((a,b)=>a.seq-b.seq).slice(-30).map(i=>({
          id:i.id,chatId:cid,senderId:i.senderId,senderName:i.senderName,
          text:typeof i.text==='string'&&i.text?i.text:i._media?'Вложение':'Сообщение',
          createdAt:i.createdAt,mine:i.mine===true,status:'sent',seq:i.seq
        }));
      return{messages};
    });
  };
}
module.exports={install};
