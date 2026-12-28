import {useEffect, useState} from 'react';
import {desktopClient as client, type Chat, type LocalHit, type Message} from './client';
import './local-results.css';

type Props = {
 owner:string; query:string; chats:Chat[]; demo?:Record<string,Message[]>;
 onOpen:(chat:Chat,message:string)=>void;
};
export function LocalResults({owner,query,chats,demo,onOpen}:Props) {
 const [offset,setOffset]=useState(0);
 const [saved,setSaved]=useState(false);
 const [page,setPage]=useState<{hits:LocalHit[],total:number}>();
 const [failed,setFailed]=useState(false);
 const ids=new Map(chats.map(c=>[c.id,c]));
 useEffect(()=>{
  let stale=false;
  async function read(){
   try{
    if(demo){
     const rows=Object.values(demo).flat().filter(m=>m.status==='sent'&&!m.deletedAt&&m.text.toLowerCase().includes(query.toLowerCase()))
      .sort((a,b)=>Date.parse(b.createdAt)-Date.parse(a.createdAt));
     setPage({total:rows.length,hits:rows.map(m=>({chatId:m.chatId,id:m.id,snippet:m.text,caption:!!m.media,createdAt:m.createdAt}))});
    }else if(client?.searchLocal){
     const result=await client.searchLocal(owner,query,offset,saved);
     if(!stale)setPage(result);
    }
    if(!stale)setFailed(false);
   }catch{if(!stale){setPage(undefined);setFailed(true)}}
  }
  const timer=setTimeout(()=>void read(),160);
  return ()=>{stale=true;clearTimeout(timer)};
 },[owner,query,offset,chats,demo,saved]);
 const visible=page?.hits.filter(hit=>ids.has(hit.chatId)&&(!saved||ids.get(hit.chatId)?.kind==='saved'));
 function move(next:number){setPage(undefined);setOffset(next)}
 return <section className="local-hits" aria-label="Поиск по сообщениям">
  <header>На этом устройстве<button aria-pressed={saved} onClick={()=>{move(0);setSaved(!saved)}}>Избранное</button></header>
  {failed?<p aria-live="polite">Локальная история недоступна</p>:!page?<p aria-live="polite">Поиск…</p>:
   !visible?.length?<p aria-live="polite">В сообщениях и подписях совпадений нет</p>:
   visible.map(hit=>{
    const chat=ids.get(hit.chatId)!;
    const start=hit.snippet.toLowerCase().indexOf(query.toLowerCase());
    const end=start+query.length;
    return <button className="local-hit" key={JSON.stringify([chat.id,hit.id])} onClick={()=>onOpen(chat,hit.id)}>
      <b>{chat.title}</b><span>{hit.caption&&'Подпись · '}{start<0?hit.snippet:<>{hit.snippet.slice(0,start)}<mark>{hit.snippet.slice(start,end)}</mark>{hit.snippet.slice(end)}</>}</span>
    </button>;
   })}
  {offset>0&&<button onClick={()=>move(Math.max(0,offset-50))}>Назад</button>}
  {!demo&&page&&offset+50<page.total&&<button onClick={()=>move(offset+50)}>Следующие результаты</button>}
 </section>;
}
