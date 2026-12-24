import {useEffect,useRef,useState} from 'react';
import {Icon} from './icons';
import type {FeedPost,NexusClient} from './client';
import {Verified} from './ContactPanel';
import {QuoteCard} from './FeedQuote';
import {PublicMedia} from './FeedExtras';
const validId=(x:unknown):x is string=>typeof x==='string'&&/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(x);
export function useIncomingPostLink(client:NexusClient|undefined,accountId:string|undefined,online:boolean,blocked=false){
 const key=online&&accountId&&client?.takePostLink&&client?.feedPost?accountId:'';
 const latest=useRef(key),[pending,setPending]=useState<{account:string;id:string}|null>(null);latest.current=key;
 const current=key&&pending?.account===key?pending.id:null;
 useEffect(()=>{setPending(null)},[key]);
 useEffect(()=>{if(!key||!client?.takePostLink||current||blocked)return;let active=true,inFlight=false;
  async function check(){if(inFlight)return;inFlight=true;try{const id=await client!.takePostLink!();if(active&&latest.current===key&&validId(id))setPending({account:key,id})}catch{}finally{inFlight=false}}
  void check();const timer=window.setInterval(check,1200);return()=>{active=false;window.clearInterval(timer)}
 },[key,client,current,blocked]);
 return{current,clear:()=>setPending(null)}
}
export function PostLinkDialog({id,client,onClose}:{id:string;client:NexusClient;onClose:()=>void}){
 const [post,setPost]=useState<FeedPost|null>(null),[busy,setBusy]=useState(false),[error,setError]=useState('');const active=useRef(true);
 useEffect(()=>{active.current=true;return()=>{active.current=false}},[]);
 async function open(){if(!client.feedPost||!validId(id)||busy)return;setBusy(true);setError('');try{const p=await client.feedPost(id);if(p.id!==id)throw Error('Сервер подтвердил другую публикацию');if(active.current)setPost(p)}catch{if(active.current)setError('Публикация недоступна или сервер не поддерживает открытие ссылки.')}finally{if(active.current)setBusy(false)}}
 return <div className="modal-backdrop" onClick={()=>!busy&&onClose()}><section className="modal-card" role="dialog" aria-modal="true" aria-label="Публикация по ссылке" onClick={e=>e.stopPropagation()}><div className="modal-head"><h2>{post?'Публикация':'Открыть публикацию Nexus?'}</h2><button className="icon-btn" aria-label="Закрыть публикацию по ссылке" onClick={onClose}><Icon name="close"/></button></div>{post?<article><div><b>{post.channel?.title||post.author.displayName}<Verified value={post.author.verified}/></b><small className="muted">@{post.author.username||'nexus'}</small></div><p className="feed-body">{post.body}</p>{post.quoted&&<QuoteCard quote={post.quoted}/>}{post.media?.map(m=><PublicMedia key={m.id} client={client} item={m}/>)}<p className="muted">Публичная лента Feed, не E2EE.</p></article>:<><p className="muted">Ссылка запрашивает публикацию из Feed через сервер Nexus. Она не устанавливает темы, не запускает файлы и не отправляет сообщения.</p>{error&&<p role="alert" className="alert">{error}</p>}<button className="primary wide" disabled={busy} onClick={()=>void open()}>{busy?'Загрузка…':'Открыть публикацию'}</button></>}</section></div>
}
