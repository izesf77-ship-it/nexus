'use strict';
// Read-only preview: no restore (may use network), sync, receipt, download,
// mutation, or MLS operation. Only known current-account chat and confirmed
// plaintext from its local cache. No stale secret from a blocked/dirty group.
function install(C,{id,fault}) {
  // Same boundary as preview. Never pass the local phrase to the server,
  // restore an account, advance read state or return raw media descriptors.
  C.prototype.searchLocal=function(owner,phrase,offset=0,scope=false) {
    return this.serial(async()=>{
      if(!owner||owner!==this.user?.id||!this.ready||!this.cache)throw fault('Локальная история недоступна');
      if(typeof phrase!=='string'||phrase.length>256||!Number.isSafeInteger(offset)||offset<0)throw fault('Некорректный поиск');
      const term=phrase.trim().toLowerCase();
      const hits=[];
      if(!term)return {hits,total:0};
      for(const [cid,chat] of this.chats) {
        const g=this.cache.groups[cid];
        if((scope===true&&!chat.saved)||((scope==='group'||scope==='direct')&&(chat.saved||chat.type!==scope))||!g||chat.id!==cid||chat.official||chat.type==='system'||chat.type==='channel'||
           g.dirty||g.blocked||(chat.saved&&!this.validSavedChat(chat)))continue;
        for(const row of g.items) {
          if(row.chatId!==cid||row.deletedAt||row.status!=='sent'||!Number.isSafeInteger(row.seq)||
             row.seq<=0||typeof row.text!=='string')continue;
          const index=row.text.toLowerCase().indexOf(term);
          if(index<0)continue;
          hits.push({chatId:cid,id:row.id,createdAt:row.createdAt,caption:!!row._media,
            author:row.mine?'Вы':typeof row.senderName==='string'?row.senderName.slice(0,100):undefined,
            snippet:(index>30?'…':'')+row.text.slice(Math.max(0,index-30),index+term.length+74)});
        }
      }
      hits.sort((a,b)=>Date.parse(b.createdAt)-Date.parse(a.createdAt));
      return {hits:hits.slice(offset,offset+50),total:hits.length};
    });
  };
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
