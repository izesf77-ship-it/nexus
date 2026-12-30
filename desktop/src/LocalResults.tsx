import {useEffect,useState,type ComponentType} from 'react';
import {desktopClient as client,type Chat,type LocalHit,type Message,type User} from './client';
import {Verified} from './ContactPanel';
import './local-results.css';

type Props = {
 owner:string; query:string; chats:Chat[]; demo?:Record<string,Message[]>;
 Avatar:ComponentType<{title:string;id:string;kind?:string;user?:User}>;
 onPerson:(user:User)=>void;
 onOpen:(chat:Chat,message:string)=>void;
};
type Scope='all'|'direct'|'group'|'saved';
const scopes={all:'Из всех чатов',direct:'Личные',group:'Группы',saved:'Избранное'};
const date=new Intl.DateTimeFormat('ru-RU',{day:'2-digit',month:'2-digit'});
function Heading({title,size,expanded,toggle}:{title:string;size:number;expanded:boolean;toggle:()=>void}){
 return <header><strong>{title}</strong>{size>3&&<button aria-expanded={expanded} onClick={toggle}>{expanded?'Свернуть':'Показать больше'}</button>}</header>;
}

// Parent keys this view by account and phrase. Directory and history are
// independent: only an explicit @handle or a confirmed username goes online.
export function LocalResults({owner,query,chats,demo,Avatar,onPerson,onOpen}:Props) {
 const [offset,setOffset]=useState(0);
 const [scope,setScope]=useState<Scope>('all');
 const [more,setMore]=useState(false),[globalMore,setGlobalMore]=useState(false);
 const [confirmed,confirm]=useState(false),[retry,setRetry]=useState(0);
 const [people,setPeople]=useState<User[]|null>();
 const [page,setPage]=useState<{hits:LocalHit[],total:number}>();
 const [failed,setFailed]=useState(false);
 const ids=new Map(chats.map(c=>[c.id,c]));
 const term=query.toLowerCase(),name=term.replace(/^@/,'');
 const matched=chats.filter(c=>c.title.toLowerCase().includes(term)||!!name&&c.peer?.username.toLowerCase().includes(name));
 const candidate=!demo&&client?.searchUsers&&/^@?[a-zA-Z0-9._-]{3,32}$/.test(query)?name:'';
 const handle=confirmed||query.startsWith('@')?candidate:'';
 const known=new Set(matched.filter(c=>c.kind==='direct').map(c=>c.peer?.id));
 const global=people?.filter(u=>{
  if(u.id===owner||u.official||u.blocked||known.has(u.id)||!u.username.toLowerCase().startsWith(handle))return false;
  known.add(u.id);return true;
 })??[];
 useEffect(()=>{
  if(!handle)return;
  let stale=false;
  setPeople(undefined);
  const timer=setTimeout(async()=>{
   try{const users=await client!.searchUsers(handle);if(!stale)setPeople(users)}
   catch{if(!stale)setPeople(null)}
  },320);
  return ()=>{stale=true;clearTimeout(timer)};
 },[owner,handle,retry]);
 useEffect(()=>{
  let stale=false;
  async function read(){
   try{
    if(demo){
     const rows=Object.values(demo).flat().filter(m=>m.status==='sent'&&!m.deletedAt&&m.text.toLowerCase().includes(term)
       &&(scope==='all'||chats.some(c=>c.id===m.chatId&&c.kind===scope)))
      .sort((a,b)=>Date.parse(b.createdAt)-Date.parse(a.createdAt));
     setPage({total:rows.length,hits:rows.slice(offset,offset+50).map(m=>({chatId:m.chatId,id:m.id,snippet:m.text,caption:!!m.media,createdAt:m.createdAt,author:m.mine?'Вы':m.senderName}))});
    }else if(client?.searchLocal){
     const result=await client.searchLocal(owner,query,offset,scope==='saved'?true:scope==='all'?false:scope);
     if(!stale)setPage(result);
    }
    if(!stale)setFailed(false);
   }catch{if(!stale){setPage(undefined);setFailed(true)}}
  }
  const timer=setTimeout(()=>void read(),160);
  return ()=>{stale=true;clearTimeout(timer)};
 },[owner,query,offset,chats,demo,scope]);
 const visible=page?.hits.filter(hit=>ids.has(hit.chatId)&&(scope==='all'||ids.get(hit.chatId)?.kind===scope));
 function move(next:number){setPage(undefined);setOffset(next)}
 return <section className="local-hits" aria-label="Поиск по сообщениям">
  {!!matched.length&&<>
   <Heading title="Чаты и люди" size={matched.length} expanded={more} toggle={()=>setMore(!more)}/>
   {matched.slice(0,more?undefined:3).map(c=><button key={c.id} className="local-person" aria-label={'Открыть чат '+c.title} onClick={()=>onOpen(c,'')}>
    <Avatar title={c.title} id={c.id} kind={c.kind} user={c.peer}/>
    <span className="local-copy"><b>{c.title}<Verified value={c.verified}/></b><small>{c.peer?.username?'@'+c.peer.username:c.kind==='group'?'Группа':c.kind==='saved'?'Избранное':'Чат'}</small></span>
   </button>)}
  </>}
  {candidate&&!handle&&<button className="local-lookup" onClick={()=>confirm(true)}>Найти @{name} в Nexus</button>}
  {!candidate&&query.startsWith('@')&&<p>Для глобального поиска введите от 3 символов имени пользователя.</p>}
  {handle&&<>
   <Heading title="Глобальный поиск" size={global.length} expanded={globalMore} toggle={()=>setGlobalMore(!globalMore)}/>
   {people===null?<button onClick={()=>setRetry(r=>r+1)}>Поиск недоступен · Повторить</button>:!people?<p>Поиск…</p>:!global.length?<p>Других пользователей не найдено</p>:
    global.slice(0,globalMore?undefined:3).map(u=><button key={u.id} className="local-person" onClick={()=>onPerson(u)}>
     <Avatar title={u.displayName||u.username} id={u.id} user={u}/>
     <span className="local-copy"><b>{u.displayName||u.username}<Verified value={u.verified}/></b><small>@{u.username}</small></span>
    </button>)}
  </>}
  <header><strong>Сообщения</strong>
    <select aria-label="Область поиска сообщений" value={scope} onChange={e=>{move(0);setScope(e.target.value as Scope)}}>
     {Object.entries(scopes).map(([id,title])=><option key={id} value={id}>{title}</option>)}
    </select>
  </header>
  {failed?<p aria-live="polite">Локальная история недоступна</p>:!page?<p aria-live="polite">Поиск…</p>:
   !visible?.length?<p aria-live="polite">В сообщениях и подписях совпадений нет</p>:
   visible.map(hit=>{
    const chat=ids.get(hit.chatId)!;
    const start=hit.snippet.toLowerCase().indexOf(term),end=start+query.length;
    return <button className="local-hit" key={JSON.stringify([chat.id,hit.id])} onClick={()=>onOpen(chat,hit.id)}>
      <Avatar title={chat.title} id={chat.id} kind={chat.kind} user={chat.peer}/>
      <span className="local-copy">
       <span className="local-title"><b>{chat.title}<Verified value={chat.verified}/></b><time>{Number.isFinite(Date.parse(hit.createdAt))&&date.format(Date.parse(hit.createdAt))}</time></span>
       {hit.author&&chat.kind==='group'&&<small>{hit.author}</small>}
       <span className="local-excerpt">{hit.caption&&'Подпись · '}{start<0?hit.snippet:<>{hit.snippet.slice(0,start)}<mark>{hit.snippet.slice(start,end)}</mark>{hit.snippet.slice(end)}</>}</span>
      </span>
    </button>;
   })}
  {offset>0&&<button onClick={()=>move(Math.max(0,offset-50))}>Назад</button>}
  {page&&offset+50<page.total&&<button onClick={()=>move(offset+50)}>Следующие результаты</button>}
 </section>;
}
