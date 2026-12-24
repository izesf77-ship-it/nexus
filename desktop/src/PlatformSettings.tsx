import {useEffect,useState} from 'react';
import type {NexusClient} from './client';
import {SettingsIconTile} from './SettingsIndex';

export function NotificationSettings({client}:{client:NexusClient}){
 const [enabled,setEnabled]=useState(false),[loaded,setLoaded]=useState(false),[busy,setBusy]=useState(false),[error,setError]=useState('');
 useEffect(()=>{let active=true;setLoaded(false);void client.getNotificationSettings().then(r=>{if(active){setEnabled(r.enabled);setLoaded(true)}}).catch(e=>{if(active)setError(String(e))});return()=>{active=false}},[client]);
 async function toggle(){setBusy(true);setError('');try{const r=await client.setNotificationSettings({enabled:!enabled});setEnabled(r.enabled)}catch(e){setError(String(e))}finally{setBusy(false)}}
 return <><div className="settings-index-row settings-index-switch-row" id="settings-notifications"><SettingsIconTile name="bellring" tone="coral"/><span className="settings-index-copy"><b>Уведомления Windows</b><span>Без имени и текста, пока Nexus запущен.</span></span><button role="switch" aria-label="Уведомления Windows" aria-checked={enabled} className={'setting-switch '+(enabled?'on':'')} disabled={busy||!loaded} onClick={()=>void toggle()}><span/></button></div>{error&&<p role="alert" className="alert settings-index-error">{error}</p>}</>;
}

export function PlatformSettings({client,onCleared}:{client:NexusClient;onCleared:()=>void}){
 const [cache,setCache]=useState<{bytes:number;messageCount:number;clearable:boolean}|null>(null),[confirm,setConfirm]=useState(false),[busy,setBusy]=useState(false),[error,setError]=useState(''),[notice,setNotice]=useState('');
 const loadCache=()=>client.getCacheInfo().then(setCache).catch(e=>setError(String(e)));
 useEffect(()=>{void loadCache()},[client]);
 async function clear(){setBusy(true);try{const r=await client.clearDecryptedCache({confirmed:true});setConfirm(false);setNotice(`Удалено локальных сообщений: ${r.cleared}`);onCleared();await loadCache()}catch(e){setError(String(e))}finally{setBusy(false)}}
 return <><section className="settings-card" id="settings-cache"><h2>Локальный кэш</h2>{cache&&<div className="setting-row"><SettingsIconTile name="archive" tone="gray"/><div className="setting-copy"><b>{(cache.bytes/1024/1024).toFixed(2)} МБ</b><span>Расшифрованных сообщений: {cache.messageCount}</span></div></div>}<p className="muted">Удаляется только локальная расшифрованная история. Ключи MLS, аккаунт, черновики и стикеры сохраняются.</p><button className="secondary wide" disabled={busy||!cache?.clearable} onClick={()=>setConfirm(true)}>Очистить локальную историю</button>{notice&&<p role="status" className="muted">{notice}</p>}</section>{error&&<p role="alert" className="alert">{error}</p>}{confirm&&<div className="modal-backdrop"><section className="modal-card" aria-modal="true" role="dialog" aria-label="Очистка истории"><h2>Удалить расшифрованную историю?</h2><p className="muted">Серверные сообщения не будут удалены, но уже обработанные старые сообщения могут стать недоступными на этом устройстве навсегда. Ключи и сеанс не удаляются. Это действие нельзя отменить.</p><div className="form-actions"><button className="secondary" disabled={busy} onClick={()=>setConfirm(false)}>Отмена</button><button className="primary danger" disabled={busy} onClick={()=>void clear()}>Удалить локальную историю</button></div></section></div>}</>;
}
