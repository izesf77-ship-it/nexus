import {useEffect,useRef,useState} from 'react';
import type {FeedChannel,NexusClient} from './client';
const codePattern=/^[A-Za-z0-9_-]{32}$/;
export function ChannelInvitePanel({client,channel}:{client:NexusClient;channel:FeedChannel}){
 const [code,setCode]=useState(''),[busy,setBusy]=useState(false),[confirm,setConfirm]=useState<'create'|'revoke'|null>(null),[notice,setNotice]=useState('');
 const alive=useRef(true);useEffect(()=>{alive.current=true;return()=>{alive.current=false}},[]);
 async function act(){const kind=confirm;if(!kind)return;setBusy(true);setNotice('');setCode('');try{
  if(kind==='create'){const r=await client.feedCreateChannelInvite!(channel.id);if(!codePattern.test(r.code))throw Error('Неверный код приглашения');if(alive.current)setCode(r.code)}
  else{await client.feedRevokeChannelInvite!(channel.id);if(alive.current)setNotice('Приглашение отозвано.')}
 }catch{if(alive.current)setNotice('Не удалось подтвердить действие. Проверьте доступность сервера.')}finally{if(alive.current){setConfirm(null);setBusy(false)}}}
 if(!channel.isPrivate||!channel.isOwner||!client.feedCreateChannelInvite||!client.feedRevokeChannelInvite)return null;
 return <section className="settings-card"><h3>Приглашения в закрытый канал</h3><p className="muted">Одноразовый код на 24 часа. Создание нового кода отменяет предыдущий. Не публикуйте код в открытой ленте.</p><div className="form-actions"><button className="secondary" disabled={busy} onClick={()=>setConfirm('create')}>Создать приглашение</button><button className="secondary" disabled={busy} onClick={()=>setConfirm('revoke')}>Отозвать приглашения</button></div>{confirm&&<div role="group" aria-label="Подтверждение приглашения"><p>Подтвердить {confirm==='create'?'создание нового приглашения':'отзыв всех действующих приглашений'}?</p><button className="secondary" disabled={busy} onClick={()=>setConfirm(null)}>Отмена</button> <button className="primary" disabled={busy} onClick={()=>void act()}>Подтвердить</button></div>}{code&&<><label>Одноразовый код<input readOnly aria-label="Одноразовый код" value={code}/></label><button className="secondary wide" onClick={()=>void navigator.clipboard.writeText(code).then(()=>setNotice('Код скопирован')).catch(()=>setNotice('Скопируйте код вручную'))}>Скопировать код</button></>}{notice&&<p role="status">{notice}</p>}</section>
}
export function JoinChannelPanel({client,onJoined}:{client:NexusClient;onJoined:(c:FeedChannel)=>void}){
 const [code,setCode]=useState(''),[confirm,setConfirm]=useState(false),[busy,setBusy]=useState(false),[error,setError]=useState('');
 const alive=useRef(true);useEffect(()=>{alive.current=true;return()=>{alive.current=false}},[]);
 if(!client.feedJoinChannel)return null;
 async function join(){setBusy(true);setError('');try{const c=await client.feedJoinChannel!(code.trim());if(alive.current){setCode('');setConfirm(false);onJoined(c)}}catch{if(alive.current){setCode('');setConfirm(false);setError('Приглашение недоступно или уже использовано. При неоднозначном результате проверьте список «Мои каналы».')}}finally{if(alive.current)setBusy(false)}}
 return <section className="settings-card"><h3>Вступить по приглашению</h3><label>Одноразовый код<input aria-label="Код приглашения в канал" value={code} maxLength={32} disabled={busy} onChange={e=>{setCode(e.target.value);setConfirm(false);setError('')}}/></label>{confirm?<><p>Код будет использован для вступления в закрытый канал.</p><button className="secondary" disabled={busy} onClick={()=>setConfirm(false)}>Отмена</button> <button className="primary" disabled={busy} onClick={()=>void join()}>Подтвердить вступление</button></>:<button className="secondary wide" disabled={!codePattern.test(code)||busy} onClick={()=>setConfirm(true)}>Вступить в канал</button>}{error&&<p role="alert">{error}</p>}</section>
}
