import {useEffect,useRef,useState} from 'react';
import type {NexusClient,Chat,Message} from './client';
import {parseMessageText} from './MessageRichText';
import {AttachmentCard} from './Media';
import {GalleryViewer} from './GalleryViewer';
import {Icon} from './icons';
import './shared-media-gallery.css';
const groups=[['photo','Фото'],['video','Видео'],['video_note','Кружки'],['document','Файлы'],['audio','Аудио'],['voice','Голосовые'],['links','Ссылки']] as const;
type Filter='overview'|'photo'|'video_only'|'video_note'|'documents'|'audio'|'voice'|'links';
const filters:[Filter,string][]=[['overview','Все'],['photo','Фото'],['video_only','Видео'],['video_note','Кружки'],['documents','Файлы'],['audio','Аудио'],['voice','Голосовые'],['links','Ссылки']];
const kindFor=(f:Filter)=>f==='video_only'?'video':f==='documents'?'document':f;
export function SharedMedia({client,chat,onClose}:{client:NexusClient;chat:Chat;onClose:()=>void}){
 const [filter,setFilter]=useState<Filter>('overview'),[items,setItems]=useState<Message[]>([]),[next,setNext]=useState<number|null>(null),[more,setMore]=useState(false),[count,setCount]=useState<number|null>(null),[busy,setBusy]=useState(false),[error,setError]=useState(''),[viewer,setViewer]=useState<Message|null>(null),[refresh,setRefresh]=useState(0);
 const generation=useRef(0);
 const valid=(m:Message)=>m.chatId===chat.id&&m.status==='sent'&&!m.deletedAt;
 useEffect(()=>{const request=++generation.current;let active=true;setBusy(true);setItems([]);setError('');setCount(null);setViewer(null);setNext(null);setMore(false);
  void client.listSharedMedia(chat.id,{filter,limit:40}).then(r=>{if(active){setItems(r.items.filter(valid));setNext(r.nextBefore);setMore(r.hasMore);setCount(r.availableCount)}}).catch(e=>{if(active)setError(e instanceof Error?e.message:String(e))}).finally(()=>{if(active)setBusy(false)});
  return()=>{active=false;if(generation.current===request)generation.current++}
 },[client,chat.id,filter,refresh]);
 async function loadMore(){if(!next||busy)return;const request=generation.current;setBusy(true);setError('');try{const r=await client.listSharedMedia(chat.id,{filter,before:next,limit:40});if(generation.current!==request)return;setItems(p=>[...p,...r.items.filter(i=>valid(i)&&!p.some(q=>q.id===i.id))]);setNext(r.nextBefore);setMore(r.hasMore);setCount(r.availableCount)}catch(e){if(generation.current===request)setError(String(e))}finally{if(generation.current===request)setBusy(false)}}
 function linksSection(){
  const seen=new Set<string>(),links:{url:string;label:string;date:string}[]=[];
  for(const m of items.filter(valid))for(const p of parseMessageText(m.text||'')){
   if(p.kind==='link'&&p.url&&!seen.has(p.url)){seen.add(p.url);links.push({url:p.url,label:p.text,date:m.createdAt})}
  }
  if(!links.length)return null;
  return <section className="gallery-section" key="links"><h3>Ссылки<span>{links.length}</span></h3><div className="gallery-list">{links.map(link=><article key={link.url}><button type="button" className="gallery-link-row" aria-label={link.label} title={link.url} disabled={!client.openMessageLink} onClick={()=>void client.openMessageLink?.(link.url).catch(e=>setError(String(e.message||e)))}><Icon name="link" size={18}/><span><b>{link.label}</b><small>{link.url}</small></span><Icon name="chevron" size={16}/></button><small>{new Date(link.date).toLocaleDateString('ru-RU')}</small></article>)}</div></section>
 }
 function section(kind:string,title:string){
  if(kind==='links')return linksSection();
  const found=items.filter(m=>valid(m)&&m.media?.kind===kind);if(!found.length)return null;
  const visual=kind==='photo'||kind==='video';
  return <section className="gallery-section" key={kind}><h3>{title}<span>{found.length}</span></h3><div className={visual?'gallery-visual-grid':kind==='video_note'?'gallery-grid':'gallery-list'}>
   {found.map(m=><article key={m.id}>{visual?<button className="gallery-visual" aria-label={'Открыть '+(kind==='photo'?'фото ':'видео ')+(m.media!.name||'')} onClick={()=>setViewer(m)}><Icon name={kind==='photo'?'image':'video'} size={30}/><span>{m.media!.name}</span>{m.media!.duration&&<small>{Math.round(m.media!.duration)} с</small>}</button>:<AttachmentCard media={m.media!} onDownload={()=>client.downloadAttachment(chat.id,m.id)}/>}<small>{new Date(m.createdAt).toLocaleDateString('ru-RU')}</small></article>)}
  </div></section>
 }
 const selectedSections=filter==='overview'?groups.map(([k,t])=>section(k,t)):groups.filter(([k])=>k===kindFor(filter)).map(([k,t])=>section(k,t));
 const visible=selectedSections.some(Boolean);
 return <><div className="modal-backdrop"><section className="modal-card shared-media" role="dialog" aria-modal="true" aria-label="Медиа и файлы" onKeyDown={e=>{if(e.key==='Escape'){e.stopPropagation();onClose()}}}><div className="modal-head"><h2>Медиа и файлы</h2><button className="icon-btn" aria-label="Закрыть медиа" onClick={onClose}><Icon name="close"/></button></div>
  <div className="gallery-heading"><p className="muted">{chat.title} · {count===null?'История просматривается':`${count} доступно на этом устройстве`}. Зашифрованные вложения без локальных ключей не отображаются.</p><button className="icon-btn" aria-label="Обновить медиа" disabled={busy} onClick={()=>setRefresh(r=>r+1)}><Icon name="refresh" size={18}/></button></div>
  <div className="theme-modes" aria-label="Категории вложений">{filters.map(([f,title])=><button key={f} type="button" className={filter===f?'active':''} aria-pressed={filter===f} onClick={()=>setFilter(f)}>{title}</button>)}</div>
  {error&&<p role="alert" className="alert">{error}</p>}{busy&&!items.length?<p className="muted">Загрузка…</p>:!visible?<div className="gallery-empty"><Icon name="image" size={36}/><b>Нет доступных файлов</b><span>Здесь появятся проверенные вложения вашей переписки. Стикеры остаются в чате.</span></div>:<div className="gallery-sections">{selectedSections}</div>}
  {more&&<button className="secondary wide" disabled={busy} onClick={()=>void loadMore()}>{busy?'Загрузка…':'Загрузить ещё'}</button>}</section></div>
  {viewer&&<GalleryViewer key={viewer.id} client={client} message={viewer} onClose={()=>setViewer(null)}/>}
 </>;
}
