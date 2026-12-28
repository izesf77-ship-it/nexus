import {useEffect,useRef,useState,type ReactNode} from 'react';
import {Icon} from './icons';
import type {NexusClient,Message} from './client';
import type {MediaDraft} from './Media';
import './PublicStickers.css';

type Item={id:string;packId:string;format:'png'|'webp';preview:string;emoji:string[];keywords:string[];width:number;height:number};
type Pack={id:string;title:string;author:string;description:string;attribution:string;license:string;category:string;version:number;count:number;cover:string;stickers:Item[]};
type State={doc:{packs:Pack[]};recent:string[];prefs:{installed:string[];favorites:string[];order:string[]};offline?:boolean;unsynced?:boolean};
const norm=(s:string)=>s.toLowerCase().replaceAll('ё','е').replaceAll('\ufe0f','').trim();
const picture=(bytes:Uint8Array,mime:string)=>URL.createObjectURL(new Blob([Uint8Array.from(bytes)],{type:mime}));
function useVisible(){
 const ref=useRef<HTMLButtonElement>(null),[visible,setVisible]=useState(false),[play,setPlay]=useState(false);
 useEffect(()=>{
  const el=ref.current;if(!el)return;
  const mq=matchMedia('(prefers-reduced-motion: reduce)');
  let inside=false;
  const update=()=>{setVisible(inside&&!document.hidden);setPlay(!mq.matches&&!el.closest(".reduce-motion"))};
  const io=new IntersectionObserver(([e])=>{inside=e.isIntersecting;update()});
  io.observe(el);mq.addEventListener('change',update);document.addEventListener('visibilitychange',update);
  return ()=>{io.disconnect();mq.removeEventListener('change',update);document.removeEventListener('visibilitychange',update)};
 },[]);
 return {ref,visible,play};
}
function Tile({client,s,click,menu,label,small=false}:{client:NexusClient;s:Item;click:()=>void;menu?:()=>void;label:string;small?:boolean}){
 const {ref,visible,play}=useVisible(),[url,setUrl]=useState('');
 useEffect(()=>{
  if(!visible)return;
  let live=true;const urls:string[]=[];
  async function load(){
   for(const action of (play&&!small&&s.format==='webp'?['preview','animation']:['preview'])){
    const b=await client.publicStickers!(action,s.id) as Uint8Array;
    if(!live||!b)return;
    const u=picture(b,action==='preview'?'image/png':'image/webp');urls.push(u);setUrl(u);
   }
  }
  void load().catch(()=>{});
  return ()=>{live=false;urls.forEach(u=>URL.revokeObjectURL(u));setUrl('')};
 },[client,s.id,s.preview,visible,play,small]);
 return <button ref={ref} className={small?'nx-cover':'nx-stamp'} title={label} aria-label={label} onClick={click} onContextMenu={e=>{if(menu){e.preventDefault();menu()}}}>{url?<img alt="" src={url}/>:s.emoji[0]||'✦'}</button>
}
export function PublicMessage({client,message:m,open}:{client:NexusClient;message:Message;open:()=>void}){
 const {ref,visible,play}=useVisible(),[url,setUrl]=useState(''),[error,setError]=useState(false);
 const pack=m.stickerPack!;
 useEffect(()=>{
  if(!visible)return;
  let live=true;const urls:string[]=[];
  async function load(){
   const f=await client.downloadAttachment(m.chatId,m.id);
   if(!live)return;
   if(f.mime!=='image/png'||f.bytes.length>524288)throw Error();
   await client.publicStickers!('check',f.bytes);
   const digest=Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',Uint8Array.from(f.bytes)))).map(x=>x.toString(16).padStart(2,'0')).join('');
   if(!live)return;
   const png=picture(f.bytes,f.mime);urls.push(png);setUrl(png);
   if(!play||!pack.publicItem)return;
   const state=await client.publicStickers!('cached') as State;
   const p=state.doc.packs.find(x=>x.id===pack.id&&x.version===pack.revision);
   const item=p?.stickers.find(x=>x.id===pack.publicItem&&x.preview===digest&&x.format==='webp');
   if(!live||!item)return;
   const b=await client.publicStickers!('local',item.id) as Uint8Array|null;
   if(!live||!b)return;
   const webp=picture(b,'image/webp');urls.push(webp);setUrl(webp);
  }
  void load().catch(()=>{if(live&&!urls.length)setError(true)});
  return ()=>{live=false;urls.forEach(u=>URL.revokeObjectURL(u));setUrl('')};
 },[client,m.id,m.chatId,visible,play,pack.id,pack.revision,pack.publicItem]);
 return <button className="nx-incoming" ref={ref} onClick={open} title={pack.title}>{url?<img src={url} alt={pack.title}/>:error?'Стикер недоступен':'Загрузка…'}<small>{pack.title}</small></button>
}
export function PublicPanel({client,initial,children,onSend,onEmoji,onClose}:{onClose:()=>void;client:NexusClient;initial?:string;children:ReactNode;onSend:(f:MediaDraft)=>void;onEmoji:(e:string)=>void}){
 const [state,set]=useState<State>(),[tab,show]=useState('Стикеры'),[page,go]=useState(initial||'Лента'),[q,search]=useState(''),[category,filter]=useState('Все'),[menu,context]=useState<Item>(),[error,warn]=useState(''),[busy,lock]=useState(false);
 const [expanded,expand]=useState(false);
 const alive=useRef(false),rpc=client.publicStickers!;
 useEffect(()=>{
  let ok=true;alive.current=true;
  void (async()=>{for(const a of ['cached','sync']){const data=await rpc(a) as State;if(!ok)return;set(data)}})().catch(()=>{if(ok)warn('Каталог временно недоступен')});
  return ()=>{alive.current=false;ok=false};
 },[rpc]);
 const packs=state?.doc.packs||[],all=packs.flatMap(p=>p.stickers),selected=packs.find(p=>p.id===page),prefs=state?.prefs;
 const installed=[...new Set([...(prefs?.order||[]),...(prefs?.installed||[])])].filter(id=>prefs?.installed.includes(id)).map(id=>packs.find(p=>p.id===id)).filter((p):p is Pack=>!!p);
 const term=norm(q);
 function navigate(id:string){go(id);search('');filter('Все');context(undefined);warn('')}
 async function action(act:string,id:string){
  if(busy)return;lock(true);warn('');
  try{
   if(act==='install'){
    const queue=[...packs.find(p=>p.id===id)!.stickers];
    await Promise.all(Array.from({length:3},async()=>{while(queue.length&&alive.current){const s=queue.shift()!;await rpc('preview',s.id);if(s.format==='webp')await rpc('animation',s.id)}}));
    if(!alive.current)return;
   }
   set(await rpc(act,id) as State);context(undefined);
  }catch{warn('Не удалось сохранить изменения. Проверьте подключение и ключ синхронизации.')}finally{lock(false)}
 }
 async function send(s:Item){
  if(busy)return;lock(true);warn('');
  try{
   const bytes=await rpc('send',s.id) as Uint8Array; if(!bytes)throw Error();
   if(!alive.current)return;
   onSend({name:'sticker.png',kind:'sticker',mime:'image/png',width:s.width,height:s.height,bytes,stickerSelection:{packId:s.packId,stickerId:s.id}});
   void rpc('recent',s.id).then(data=>{if(alive.current)set(prev=>prev&&({...prev,recent:(data as State).recent}))}).catch(()=>{});
  }catch{warn('Стикер недоступен')}finally{lock(false)}
 }
 const items=(ids:string[])=>ids.map(id=>all.find(s=>s.id===id)).filter((s):s is Item=>!!s);
 const results=term?packs.flatMap(p=>p.stickers.filter(s=>norm([p.title,p.category,...s.emoji,...s.keywords].join(' ')).includes(term))):page==='Недавние'?items(state?.recent||[]):page==='Избранное'?items(prefs?.favorites||[]):selected?.stickers||all;
 const tile=(s:Item)=><Tile key={s.id} client={client} s={s} click={()=>void send(s)} menu={()=>context(s)} label={s.keywords[2]||s.emoji[0]||'Стикер'}/>;
 const grid=(list:Item[])=>list.length?<div className="nx-grid">{list.map(tile)}</div>:<p className="muted">Здесь пока нет стикеров</p>;
 const fav=!!menu&&prefs?.favorites.includes(menu.id);
 const covers=[...installed,...packs.filter(p=>!installed.includes(p)).slice(0,Math.max(0,8-installed.length))];
 const favoriteItems=items(prefs?.favorites||[]);
 const section=(name:string,icon:string)=><button type="button" aria-label={name} title={name} aria-pressed={page===name&&!term&&tab==='Стикеры'} onClick={()=>{show('Стикеры');navigate(name)}}>{icon==='clock'?<svg width="21" height="21" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 6v6l4 2"/></svg>:<Icon name={icon} size={21}/>}</button>;
 return <div className={'nx-library'+(expanded?' nx-expanded':'')}>
  <div className="nx-tools">
   <div className="nx-row nx-rail">
    {section('Каталог','plus')}{section('Лента','sticker')}{section('Избранное','bookmark')}{section('Недавние','clock')}
    {covers.map(p=><Tile small key={p.id} client={client} s={p.stickers.find(s=>s.id===p.cover)!} label={p.title} click={()=>{show('Стикеры');navigate(p.id)}}/>)}
   </div>
   <button aria-label={expanded?'Свернуть':'Развернуть'} onClick={()=>expand(!expanded)}><Icon name="chevron" style={{transform:expanded?'rotate(90deg)':'rotate(-90deg)'}} size={19}/></button>
   <button aria-label="Закрыть стикеры" onClick={onClose}><Icon name="close" size={19}/></button>
  </div>
  <div className="nx-tabs"><nav>{['GIF','Стикеры','Эмодзи'].map(t=><button key={t} aria-pressed={tab===t&&page!=='Мои'} onClick={()=>{show(t);navigate('Лента')}}>{t}</button>)}</nav>{section('Мои','settings')}</div>
  {tab==='Эмодзи'?<div className="nx-grid nx-emoji">{Array.from(new Set(['😀','😂','😍','🥰','👍','❤️','🔥','👏','🎉','😎','🤔','🤝','💯','👋','✨',...all.flatMap(s=>s.emoji)])).map(e=><button key={e} onClick={()=>onEmoji(e)}>{e}</button>)}</div>:<>
   {page==='Мои'?<div className="nx-scroll nx-private">{children}</div>:<>
    <div className="nx-find"><Icon name="search" size={18}/><input type="search" aria-label="Поиск стикеров" value={q} placeholder="Поиск" onChange={e=>{search(e.target.value);context(undefined)}}/>
     {!q?['❤️','👍','👎','🎉','👋','😂','😢'].map(e=><button key={e} onClick={()=>{context(undefined);search(e)}}>{e}</button>):<button aria-label="Очистить поиск" onClick={()=>search('')}><Icon name="close" size={16}/></button>}
    </div>
    {error?<p role="alert">{error}</p>:state?.offline?<small>Офлайн · доступны сохранённые стикеры</small>:state?.unsynced?<small>Библиотека не синхронизирована</small>:null}
    {menu&&<div className="nx-row nx-menu" role="menu"><button onClick={()=>void action(fav?'unfavorite':'favorite',menu.id)}>{fav?'Убрать из избранного':'В избранное'}</button><button onClick={()=>navigate(menu.packId)}>Открыть набор</button><button onClick={()=>context(undefined)}>Закрыть</button></div>}
    <div key={page+term+tab} className="nx-scroll">
    {tab==='GIF'?grid(results.filter(s=>s.format==='webp')):term||page==='Избранное'||page==='Недавние'?grid(results):page==='Лента'?<>
     {packs.length>0&&<><h4>Подборка Nexus</h4><div className="nx-row nx-featured">{packs.map(p=>tile(p.stickers[0]))}</div></>}
     {favoriteItems.length>0&&<><h4>Избранные стикеры</h4>{grid(favoriteItems)}</>}
     <h4>Недавние</h4><div className="nx-grid"><button className="nx-create" onClick={()=>navigate('Мои')}><Icon name="plus" size={25}/>Создать стикер</button>{items(state?.recent||[]).map(tile)}</div>
     {(installed.length?installed:packs.slice(0,2)).map(p=><section key={p.id}><h4><button onClick={()=>navigate(p.id)}>{p.title}</button></h4>{grid(p.stickers)}</section>)}
    </>:<>
     {!selected&&<div className="nx-row">{['Все',...new Set(packs.map(p=>p.category))].map(c=><button key={c} aria-pressed={category===c} onClick={()=>filter(c)}>{c}</button>)}</div>}
     {!packs.length&&<p className="muted">{state?.offline?'Откройте «Мои» для встроенных наборов':'Нет доступных наборов'}</p>}
     {(selected?[selected]:packs.filter(p=>category==='Все'||p.category===category)).map(p=>{
      const added=installed.some(x=>x.id===p.id);
      return <section className="nx-pack" key={p.id}>
       <header><button onClick={()=>navigate(p.id)}><strong>{p.title}</strong><small>{p.category} · {p.count}</small></button><button className="nx-action" disabled={busy} onClick={()=>void action(added?'remove':'install',p.id)}>{busy?'…':added?'Удалить':'Добавить'}</button></header>
       {selected&&<><div className="nx-row"><button onClick={()=>navigate('Каталог')}>Все наборы</button>{added&&<button disabled={busy} onClick={()=>void action('first',p.id)}>В начало</button>}<button onClick={()=>void send(p.stickers.find(s=>s.id===p.cover)!)} title="Отправить обложку со ссылкой на набор в этот чат">Поделиться</button></div><details><summary>{p.author} · {p.license}</summary>{p.description}<br/>{p.attribution}</details></>}
       {grid(selected?p.stickers:p.stickers.slice(0,5))}
      </section>
     })}
    </>}
    </div>
   </>}
  </>}
 </div>
}
