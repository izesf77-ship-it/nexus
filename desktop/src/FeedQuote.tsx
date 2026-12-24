import {useState} from 'react';
import {Icon} from './icons';
import type {FeedPost,NexusClient} from './client';
import {Verified} from './ContactPanel';
export function QuoteCard({quote}:{quote:NonNullable<FeedPost['quoted']>}){
 return <blockquote className="settings-card feed-quote-card"><b>{quote.channel?.title||quote.author.displayName}<Verified value={quote.author.verified}/></b><small className="muted">@{quote.author.username||'nexus'}</small><p>{quote.body}</p>{!!quote.media?.length&&<p className="muted">{quote.media.length} вложений в исходной публикации</p>}</blockquote>
}
export function QuoteDialog({post,client,onClose,onCreated}:{post:FeedPost;client:NexusClient;onClose:()=>void;onCreated:(p:FeedPost)=>void}){
 const [body,setBody]=useState(''),[busy,setBusy]=useState(false),[confirmed,setConfirmed]=useState(false),[error,setError]=useState('');
 async function publish(){if(!confirmed||busy)return;setBusy(true);setError('');try{const p=await client.feedCreatePost({text:body.trim(),quoteOf:post.id});onCreated(p)}catch(e){setError(e instanceof Error?e.message:String(e));setBusy(false)}}
 return <div className="modal-backdrop" onClick={()=>!busy&&onClose()}><section role="dialog" aria-modal="true" aria-label="Цитировать публикацию" className="modal-card" onClick={e=>e.stopPropagation()}><div className="modal-head"><h2>Цитировать публикацию</h2><button className="icon-btn" disabled={busy} aria-label="Закрыть цитату" onClick={onClose}><Icon name="close"/></button></div><QuoteCard quote={post}/><textarea className="form-textarea" aria-label="Текст цитаты" maxLength={4000} value={body} onChange={e=>setBody(e.target.value)} disabled={busy} placeholder="Ваш комментарий к публикации (необязательно)"/><label className="check-label"><input type="checkbox" checked={confirmed} disabled={busy} onChange={e=>setConfirmed(e.target.checked)}/> Согласен: комментарий и ссылка на публикацию будут доступны читателям Feed и серверу, это не E2EE.</label>{error&&<p role="alert" className="alert">{error}</p>}<button className="primary wide" disabled={!confirmed||busy} onClick={()=>void publish()}>Опубликовать цитату</button></section></div>
}
