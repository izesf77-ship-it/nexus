import {useEffect,useRef,useState} from 'react';
import {Icon} from './icons';
import type {DiagnosticLogEntry,DiagnosticLogSnapshot,NexusClient} from './client';
import './diagnostic-logs.css';

// The iOS/Android detector uses a rolling 1.2 second total window, not 1.2s
// between each click. Reset after the third; clicks elsewhere interrupt.
export const TRIPLE_TAP_WINDOW=1200;
export function isTripleTap(taps:number[],at:number){
 if(!Number.isFinite(at)){taps.length=0;return false}
 const current=taps.filter(t=>at>=t&&at-t<=TRIPLE_TAP_WINDOW);current.push(at);
 const open=current.length>=3;taps.splice(0,taps.length,...(open?[]:current));return open;
}
export function useDiagnosticGesture(sessionKey:string){
 const taps=useRef<number[]>([]),[opened,setOpened]=useState('');
 const reset=()=>{taps.current.length=0};
 const close=()=>{reset();setOpened('')};
 const open=!!sessionKey&&opened===sessionKey;
 useEffect(()=>{taps.current.length=0;setOpened('')},[sessionKey]);
 useEffect(()=>{const interrupt=(e:PointerEvent)=>{if(!(e.target instanceof Element)||!e.target.closest('[data-nx-chats-tab]'))reset()};document.addEventListener('pointerdown',interrupt,true);return()=>document.removeEventListener('pointerdown',interrupt,true)},[]);
 function tap(){
  if(!sessionKey||open)return false;
  if(isTripleTap(taps.current,performance.now())){setOpened(sessionKey);return true}
  return false
 }
 return{open,tap,close,reset};
}

const AREA_LABELS={app:'Приложение',auth:'Вход',api:'Сеть',sync:'Синхронизация',send:'Отправка',mls:'MLS',ipc:'IPC'} as const;
const CODES=new Set([
 'core_unavailable','auth_failed','auth_completed','restore_failed','restore_completed','signout_completed',
 'api_failed','api_access_refresh','api_response_invalid','client_failed','sync_failed','send_failed','mls_failed','mls_unavailable','ipc_failed',
 'network','invalid_credentials','invalid_keypackage','no_keypackage','forbidden','device_error','rate_limited','session_expired',
 'group_bootstrap_pending','direct_reset_conflict','direct_reset_receipt','direct_rekey_pending',
 'group_mismatch','sender_mismatch','roster_mismatch','join_failed','process_failed','replace_failed',
 'call_no_mls','calls_unverified','calls_retirement_failed','call_invalid','call_credentials'
]);
const LEVEL_LABELS={info:'Информация',warn:'Предупреждения',error:'Ошибки'} as const;
function cleanSnapshot(raw:unknown):DiagnosticLogSnapshot{
 if(!raw||typeof raw!=='object'||!('entries' in raw)||!Array.isArray(raw.entries)||raw.entries.length>500||!('dropped' in raw)||!Number.isSafeInteger(raw.dropped)||Number(raw.dropped)<0)throw Error('invalid snapshot');
 const entries:DiagnosticLogEntry[]=[];
 for(const x of raw.entries.slice(-200)){
  if(!x||typeof x!=='object'||!Number.isSafeInteger(x.at)||x.at<0||x.at>8.64e15||!Object.hasOwn(AREA_LABELS,x.area)||!Object.hasOwn(LEVEL_LABELS,x.level)||typeof x.code!=='string'||!CODES.has(x.code))continue;
  entries.push({at:x.at,level:x.level,area:x.area,code:x.code,...(Number.isInteger(x.status)&&x.status>=100&&x.status<=599?{status:x.status}:{})})
 }
 return{entries,dropped:Number(raw.dropped)}
}
function exportText(s:DiagnosticLogSnapshot){
 return ['Nexus Desktop — локальная диагностика',`Записей: ${s.entries.length}; вытеснено: ${s.dropped}`,'',...s.entries.map(e=>`${new Date(e.at).toISOString()} | ${e.level.toUpperCase()} | ${e.area} | ${e.code}${e.status!==undefined?' | HTTP '+e.status:''}`)].join('\n')
}
export function DiagnosticLogsDialog({client,preview,cryptoReady,onClose}:{client?:NexusClient;preview:boolean;cryptoReady:boolean;onClose:()=>void}){
 const ref=useRef<HTMLDialogElement>(null),mounted=useRef(false),epoch=useRef(0),inFlight=useRef(false),clearingRef=useRef(false);
 const available=!!(!preview&&client?.getDiagnosticLogs);
 const [snapshot,setSnapshot]=useState<DiagnosticLogSnapshot|null>(null),[error,setError]=useState(''),[notice,setNotice]=useState(''),[busy,setBusy]=useState(false),[clearing,setClearing]=useState(false),[confirm,setConfirm]=useState(false);
 const [level,setLevel]=useState<keyof typeof LEVEL_LABELS|'all'>('all'),[area,setArea]=useState<keyof typeof AREA_LABELS|'all'>('all'),[query,setQuery]=useState('');
 const visible=(snapshot?.entries??[]).filter(e=>(level==='all'||e.level===level)&&(area==='all'||e.area===area)&&(!query.trim()||e.code.includes(query.trim().toLowerCase())||String(e.status??'').includes(query.trim()))).slice().reverse();
 const counts={info:0,warn:0,error:0};for(const e of snapshot?.entries??[])counts[e.level]++;
 async function refresh(manual=false){
  if(!available||!client?.getDiagnosticLogs||inFlight.current||clearingRef.current)return;
  const n=epoch.current;inFlight.current=true;if(manual)setBusy(true);
  try{const clean=cleanSnapshot(await client.getDiagnosticLogs());if(mounted.current&&n===epoch.current){setSnapshot(clean);setError('')}}catch{if(mounted.current&&n===epoch.current){setSnapshot(null);setError('Не удалось получить локальный журнал. Повторите запрос.')}}finally{inFlight.current=false;if(mounted.current&&n===epoch.current)setBusy(false)}
 }
 useEffect(()=>{
  mounted.current=true;const el=ref.current;el?.showModal();
  return()=>{mounted.current=false;epoch.current++;if(el?.open)el.close()}
 },[]);
 useEffect(()=>{
  if(!available)return;
  void refresh(true);const timer=window.setInterval(()=>void refresh(),1000);
  return()=>{window.clearInterval(timer)}
 },[client,available]);
 async function clear(){
  if(!available||!client?.clearDiagnosticLogs||clearingRef.current||!confirm)return;
  clearingRef.current=true;epoch.current++;setClearing(true);setBusy(false);setNotice('');setError('');
  try{const result=await client.clearDiagnosticLogs();if(result!==true)throw Error('clear failed');if(mounted.current){setSnapshot({entries:[],dropped:0});setNotice('Локальный журнал очищен.');setConfirm(false)}}catch{if(mounted.current){setSnapshot(null);setError('Не удалось подтвердить очистку. Обновите журнал.');setConfirm(false)}}finally{clearingRef.current=false;if(mounted.current){setClearing(false);void refresh()}}
 }
 async function copy(){if(!snapshot)return;try{await navigator.clipboard.writeText(exportText(snapshot));if(mounted.current)setNotice('Журнал скопирован.')}catch{if(mounted.current)setNotice('Буфер обмена недоступен. Используйте экспорт TXT.')}}
 function download(){if(!snapshot)return;const url=URL.createObjectURL(new Blob([exportText(snapshot)],{type:'text/plain;charset=utf-8'})),a=document.createElement('a');a.href=url;a.download='nexus-diagnostic-logs.txt';a.click();window.setTimeout(()=>URL.revokeObjectURL(url),2000);setNotice('Файл подготовлен.')}
 return <dialog ref={ref} className="diagnostic-logs-dialog" aria-label="Диагностика" onCancel={e=>{e.preventDefault();onClose()}} onKeyDown={e=>{if(e.key==='Escape'){e.preventDefault();e.stopPropagation();onClose()}}}>
  <header className="diagnostic-logs-header"><span className="diagnostic-logs-icon"><Icon name="archive" size={25}/></span><div><span className="eyebrow">NEXUS DESKTOP · ЛОКАЛЬНО</span><h2>Диагностика</h2><p>Журнал событий приложения</p></div><div className="diagnostic-logs-header-actions"><button className="icon-btn" title="Обновить журнал" aria-label="Обновить журнал" disabled={!available||busy||clearing} onClick={()=>void refresh(true)}><Icon name="refresh"/></button><button className="icon-btn" aria-label="Закрыть диагностику" title="Закрыть диагностику (Esc)" onClick={onClose}><Icon name="close"/></button></div></header>
  <div className="diagnostic-logs-body">
   <section className="diagnostic-logs-status"><div className="diagnostic-logs-status-title"><Icon name="shield" size={18}/><h3>Состояние</h3><span className="diagnostic-logs-local">Только на устройстве</span></div><div className="diagnostic-logs-state"><span>Сессия: <b>{preview?'Демо':'Вход выполнен'}</b></span><span>Криптографическое ядро: <b>{preview?'Не используется':cryptoReady?'Доступно':'Не активно'}</b></span><span>Лог: <b>{available?snapshot?'Доступен':'Ожидание данных':'Недоступен'}</b></span></div><div className="diagnostic-logs-counts"><div><span>Информация</span><b>{snapshot?counts.info:'—'}</b></div><div className="diag-warn"><span>Предупреждения</span><b>{snapshot?counts.warn:'—'}</b></div><div className="diag-error"><span>Ошибки</span><b>{snapshot?counts.error:'—'}</b></div><div><span>Вытеснено</span><b>{snapshot?snapshot.dropped:'—'}</b></div></div></section>
   <div className="diagnostic-logs-controls"><div className="diagnostic-logs-filters" role="group" aria-label="Уровень события">{(['all','info','warn','error'] as const).map(f=><button key={f} type="button" aria-pressed={level===f} className={level===f?'active':''} onClick={()=>setLevel(f)}>{f==='all'?'Все':LEVEL_LABELS[f]}</button>)}</div><div className="diagnostic-logs-query"><label><span>Категория</span><select aria-label="Категория события" value={area} onChange={e=>setArea(e.target.value as typeof area)}><option value="all">Все категории</option>{Object.entries(AREA_LABELS).map(([v,label])=><option key={v} value={v}>{label}</option>)}</select></label><label><span>Поиск по коду</span><input aria-label="Поиск по коду" placeholder="Например, network" maxLength={70} value={query} onChange={e=>setQuery(e.target.value)}/></label></div></div>
   <div className="diagnostic-logs-actions"><button className="secondary" disabled={!snapshot||clearing} onClick={()=>void copy()}><Icon name="copy" size={17}/>Копировать журнал</button><button className="secondary" disabled={!snapshot||clearing} onClick={download}><Icon name="download" size={17}/>Экспорт TXT</button><button className="secondary diagnostic-clear" disabled={!available||!snapshot||!client?.clearDiagnosticLogs||clearing} onClick={()=>{setConfirm(true);setNotice('')}}><Icon name="trash" size={17}/>Очистить журнал</button></div>
   {confirm&&<section className="diagnostic-logs-confirm" role="group" aria-label="Подтверждение очистки"><h3>Очистить журнал диагностики?</h3><p>Записи будут удалены с этого устройства. Это не удалит чаты и не изменит настройки. Отменить действие нельзя.</p><div className="form-actions"><button className="secondary" disabled={clearing} onClick={()=>setConfirm(false)}>Отмена</button><button className="primary danger" disabled={clearing} onClick={()=>void clear()}>{clearing?'Очистка…':'Подтвердить очистку'}</button></div></section>}
   {notice&&<p role="status" className="diagnostic-logs-notice">{notice}</p>}{error&&<p role="alert" className="alert">{error}</p>}
   <div className="diagnostic-logs-list-title"><h3>События</h3><span>{snapshot?`${visible.length} из ${snapshot.entries.length}`:'—'}</span></div>
   {!available?<div className="diagnostic-logs-empty"><Icon name="info" size={28}/><p>{preview?'Журнал недоступен в демо. Реальные записи не подставляются.':'Журнал недоступен в этой сборке.'}</p></div>:!snapshot?<div className="diagnostic-logs-empty"><Icon name="archive" size={28}/><p>{error?'Нет доступных записей.':'Чтение локального журнала…'}</p></div>:!visible.length?<div className="diagnostic-logs-empty"><Icon name="archive" size={28}/><p>{snapshot.entries.length?'Нет записей по выбранным фильтрам.':'Пока нет записей. Ошибки и служебные события появятся здесь.'}</p></div>:<ol className="diagnostic-logs-list">{visible.map((e,i)=><li className={'diagnostic-log-row diag-level-'+e.level} key={e.at+':'+e.area+':'+e.code+':'+i}><div className="diagnostic-log-meta"><time dateTime={new Date(e.at).toISOString()}>{new Date(e.at).toLocaleTimeString('ru-RU',{hour:'2-digit',minute:'2-digit',second:'2-digit'})}</time><span className={'diagnostic-level diagnostic-level-'+e.level}>{e.level.toUpperCase()}</span><span>{AREA_LABELS[e.area as keyof typeof AREA_LABELS]}</span>{e.status!==undefined&&<span className="diagnostic-http">HTTP {e.status}</span>}</div><code>{e.code}</code></li>)}</ol>}
   <footer className="diagnostic-logs-footer"><Icon name="lock" size={16}/>Локальный журнал хранится только в памяти приложения: до 200 записей. Ключи, тексты сообщений, идентификаторы, адреса и секреты не отображаются. Автоматической отправки нет; копирование и экспорт только по вашему действию.</footer>
  </div>
 </dialog>
}
