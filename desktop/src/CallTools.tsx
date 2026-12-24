import {useEffect,useRef,useState} from 'react';
import {Icon} from './icons';
import type {CallBridge,CallCapabilities,CallKind,CallRecord,CallSnapshot} from './callTypes';
import type {Chat} from './client';
import './calls.css';
const labels={ringing:'Ожидание ответа',active:'Принят',ended:'Завершён',missed:'Пропущен',declined:'Отклонён',busy:'Занят',failed:'Ошибка'};
function CallHistory({client,capability,close}:{client:CallBridge;capability?:CallCapabilities;close:()=>void}){
 const [rows,setRows]=useState<CallRecord[]>([]),[more,setMore]=useState(false),[busy,setBusy]=useState(false),[error,setError]=useState('');
 const requestVersion=useRef(0);const load=async(before?:string)=>{if(!client.callHistory)return;const version=++requestVersion.current;setBusy(true);setError('');try{const result=await client.callHistory(before,50);if(requestVersion.current!==version)return;setRows(old=>before?[...old,...result.calls.filter(c=>!old.some(o=>o.id===c.id))]:result.calls);setMore(result.hasMore);}catch{if(requestVersion.current===version)setError('История звонков недоступна на текущем сервере.');}finally{if(requestVersion.current===version)setBusy(false);}};
 useEffect(()=>{void load();const key=(e:KeyboardEvent)=>{if(e.key==='Escape')close()};window.addEventListener('keydown',key);return()=>{requestVersion.current++;window.removeEventListener('keydown',key)}},[client]);
 return <div className="call-overlay"><section role="dialog" aria-modal="true" aria-label="История звонков" className="call-window"><header><h2>История звонков</h2><button className="icon-btn" aria-label="Закрыть историю звонков" onClick={close}><Icon name="close"/></button></header>{capability&&!capability.enabled&&<p className="call-notice">{capability.reason}</p>}
 {error&&<p role="alert" className="call-notice">{error}</p>}
 {busy&&!rows.length?<p role="status">Загрузка…</p>:!rows.length&&!error?<p>Звонков пока нет.</p>:<div className="call-history-list">{rows.map(c=><article key={c.id}><span className="call-kind">{c.kind==='video'?<Icon name="video"/>:<Icon name="phone"/>}</span><div><b>{c.peer?.title||'Собеседник'}</b><small>{c.incoming?'Входящий':'Исходящий'} · {c.kind==='video'?'Видео':'Аудио'} · {labels[c.status]}</small><time>{new Date(c.startedAt).toLocaleString('ru-RU')}</time></div></article>)}</div>}
 <footer><button className="secondary" disabled={busy} onClick={()=>void load()}>Обновить</button>{more&&<button className="secondary" disabled={busy||!rows.length} onClick={()=>void load(rows.at(-1)?.id)}>Ещё</button>}</footer></section></div>
}
export function CallTools({client,chat,online,userId}:{client?:CallBridge;chat?:Chat;online:boolean;userId?:string}){
 const [cap,setCap]=useState<CallCapabilities>(),[history,setHistory]=useState(false),[snapshot,setSnapshot]=useState<CallSnapshot>(),[busy,setBusy]=useState(false),[error,setError]=useState(''),[connected,setConnected]=useState(false),[muted,setMuted]=useState(false),[dismissed,setDismissed]=useState('');
 const mounted=useRef<HTMLDivElement>(null),media=useRef<import('./liveKitCall').LiveKitCall|undefined>(undefined), generation=useRef(0);
 const clearMedia=()=>{generation.current++;void media.current?.stop();media.current=undefined;setConnected(false);setMuted(false)};
 useEffect(()=>{setCap(undefined);setSnapshot(undefined);setDismissed('');setHistory(false);setError('');clearMedia();if(!online||!client?.getCallCapabilities)return;let active=true;client.getCallCapabilities().then(c=>{if(active)setCap(c)}).catch(()=>{});return()=>{active=false;clearMedia()}},[online,client,userId]);
 useEffect(()=>{if(!online||!cap?.enabled||!client?.pollCall)return;let alive=true,processing=false;
  const poll=async()=>{if(processing||!alive)return;processing=true;try{const result=await client.pollCall!();if(!alive)return;setSnapshot(result);}catch{if(alive){clearMedia();setError('Связь со службой звонков потеряна. Медиа остановлено.')}}finally{processing=false}};
  void poll();const timer=setInterval(()=>void poll(),2500);
  return()=>{alive=false;clearInterval(timer);clearMedia()};
 },[online,cap?.enabled,client,userId]);
 async function control(id:string,action:'accept'|'reject'|'cancel'|'end'){
  if(!client?.controlCall||busy)return;setBusy(true);setError('');if(action!=='accept')clearMedia();try{const result=await client.controlCall(id,action);setSnapshot(result);}catch{setError('Сервер не подтвердил действие. Состояние будет проверено заново.');}finally{setBusy(false)}
 }
 async function start(kind:CallKind){if(!client?.startCall||!chat||!cap?.enabled||busy)return;setBusy(true);setError('');try{setSnapshot(await client.startCall(chat.id,kind));}catch{setError('Не удалось начать защищённый звонок.');}finally{setBusy(false)}}
 const call=snapshot?.call,id=call?.id,epoch=snapshot?.mediaEpoch;
 useEffect(()=>{
  if(!online||!cap?.enabled||snapshot?.stage!=='secured'||!id||epoch===undefined||!client?.callMediaGrant){clearMedia();return;}
  const gen=++generation.current;let local:import('./liveKitCall').LiveKitCall|undefined;
  const failure=()=>{if(gen===generation.current){clearMedia();setError('Защищённое медиа не подтверждено. Звонок остановлен.');void client.controlCall?.(id,'end').catch(()=>{});}};
  (async()=>{try{const grant={...await client.callMediaGrant!(id)};if(gen!==generation.current){grant.key='';grant.token='';return;}const mod=await import('./liveKitCall');if(gen!==generation.current||!mounted.current){grant.key='';grant.token='';throw Error();}local=new mod.LiveKitCall(mounted.current,failure);media.current=local;try{await local.connect(grant);}finally{grant.key='';grant.token='';}if(gen!==generation.current){await local.stop();return;}setConnected(true);}catch{failure()}})();
  return()=>{generation.current++;void local?.stop();if(media.current===local)media.current=undefined;setConnected(false)};
 },[online,cap?.enabled,client,id,epoch,snapshot?.stage]);
 if(!online||!client?.callHistory)return null;
 return <><button className="icon-btn" title="История звонков" aria-label="История звонков" onClick={()=>setHistory(true)}><Icon name="phone"/></button>
 {cap?.enabled&&chat?.kind==='direct'&&chat.canSend&&!chat.peer?.blocked&&(!call||!['ringing','active'].includes(call.status))&&<><button className="icon-btn" title="Аудиозвонок" aria-label="Аудиозвонок" disabled={busy} onClick={()=>void start('audio')}><Icon name="phone"/></button><button className="icon-btn" title="Видеозвонок" aria-label="Видеозвонок" disabled={busy} onClick={()=>void start('video')}><Icon name="video"/></button></>}
 {history&&<CallHistory client={client} capability={cap} close={()=>setHistory(false)}/>}
 {call&&snapshot&&snapshot.stage!=='idle'&&dismissed!==call.id&&<div className="call-overlay"><section role="dialog" aria-modal="true" aria-label="Звонок" className="call-window live-call"><h2>{call.peer?.title||'Собеседник'}</h2><p>{connected?'Медиа подключено':snapshot.stage==='incoming'?'Входящий звонок':snapshot.stage==='outgoing'?'Ожидание ответа':snapshot.stage==='handshake'||snapshot.stage==='secured'?'Подтверждение защищённого медиаканала…':snapshot.stage==='other-device'?'Звонок принят на другом устройстве':labels[call.status]}</p>{(snapshot.issue||error)&&<p role="alert">{snapshot.issue||error}</p>}<div ref={mounted} className="call-media"/>
 <footer>{snapshot.stage==='incoming'&&<><button className="secondary" disabled={busy} onClick={()=>void control(call.id,'accept')}>Принять</button><button className="secondary danger" disabled={busy} onClick={()=>void control(call.id,'reject')}>Отклонить</button></>}{snapshot.stage==='outgoing'&&<button className="secondary danger" disabled={busy} onClick={()=>void control(call.id,'cancel')}>Отмена</button>}{['handshake','secured'].includes(snapshot.stage)&&<><button className="secondary" disabled={!connected} onClick={()=>void media.current?.setMuted(!muted).then(()=>setMuted(!muted)).catch(()=>clearMedia())}>{muted?'Включить микрофон':'Выключить микрофон'}</button><button className="secondary danger" disabled={busy} onClick={()=>void control(call.id,'end')}>Завершить</button></>}{['terminal','other-device'].includes(snapshot.stage)&&<button className="secondary" onClick={()=>{setDismissed(call.id);setError('')}}>Закрыть</button>}</footer>
 </section></div>}
 {!call&&error&&<span role="alert" className="call-small-error" title={error}>{error}</span>}</>
}
