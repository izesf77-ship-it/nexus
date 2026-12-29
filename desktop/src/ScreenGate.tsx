import {useEffect,useState,type ReactNode} from 'react';
import {desktopClient as api,type ScreenState} from './client';
import {Icon} from './icons';
import './screen-lock.css';

const unavailable:ScreenState={enabled:true,locked:true,unavailable:true,wait:0};
function useLock(){
 const [state,set]=useState<ScreenState|null>(null);
 useEffect(()=>{
  if(!api?.screenLock)return;
  let active=true,changed=false;
  const unsubscribe=api.onScreenLock?.(s=>{changed=true;set(s)});
  void api.screenLock('status').then(s=>{if(active&&!changed)set(s)},()=>{if(active&&!changed)set(unavailable)});
  return ()=>{active=false;unsubscribe?.()}
 },[]);
 return state
}

function PinForm({action,onDone,wait}:{action:'enable'|'unlock'|'disable',onDone:()=>void,wait:number}){
 const [code,setCode]=useState(''),[repeat,confirm]=useState(''),[busy,working]=useState(false);
 const [error,warn]=useState(''),[seconds,tick]=useState(wait);
 useEffect(()=>{
  if(!seconds)return;
  const id=setTimeout(()=>tick(s=>Math.max(0,s-1)),1000);
  return ()=>clearTimeout(id)
 },[seconds]);
 const enabling=action==='enable';
 async function submit(){
  if(!api?.screenLock||busy||seconds||code.length!==6)return;
  if(enabling&&repeat!==code){warn('Коды не совпадают');return}
  working(true);warn('');setCode('');confirm('');
  try{
   const next=await api.screenLock(action,code);
   if(next.unavailable)warn('Защищённое хранилище недоступно');
   else if(next.locked||next.enabled===(action==='disable')){tick(next.wait);warn('Проверьте PIN-код')}
   else onDone()
  }catch{warn('Не удалось проверить код. Повторите попытку.')}
  finally{working(false)}
 }
 return <form className="nx-pin" onSubmit={e=>{e.preventDefault();void submit()}}>
  <input autoFocus aria-label="PIN-код" type="password" inputMode="numeric" autoComplete="off" maxLength={6} placeholder="6 цифр"
   value={code} disabled={busy||seconds>0} onChange={e=>setCode(e.target.value.replace(/\D/g,''))}/>
  {enabling&&<input aria-label="Повторите PIN-код" type="password" inputMode="numeric" autoComplete="off" maxLength={6}
   placeholder="Повторите код" value={repeat} disabled={busy} onChange={e=>confirm(e.target.value.replace(/\D/g,''))}/>}
  {(seconds>0||error)&&<p role="alert">{seconds?'Повторите через '+seconds+' с':error}</p>}
  <button className="primary wide" disabled={busy||seconds>0||code.length!==6||(enabling&&repeat.length!==6)}>
   {enabling?'Сохранить код':action==='unlock'?'Разблокировать':'Отключить защиту'}
  </button>
 </form>
}

function theme(){
 try{
  const chosen=localStorage.getItem('nexus-theme');
  return chosen==='light'||(chosen==='system'&&matchMedia('(prefers-color-scheme:light)').matches)?'theme-light':''
 }catch{return ''}
}

export function ScreenGate({children}:{children:ReactNode}){
 const state=useLock();
 if(!api?.screenLock)return children;
 if(!state)return null;
 if(!state.locked)return children;
 return <main className={'app nx-locked '+theme()}>
  <section>
   <span><Icon name="lock" size={32}/></span>
   <h1>Nexus заблокирован</h1>
   {state.unavailable?<p>Не удалось открыть защищённое хранилище Windows. Перезапустите приложение в своём профиле.</p>:
    <><p>Введите PIN-код для этого компьютера</p><PinForm action="unlock" wait={state.wait} onDone={()=>{}}/></>}
  </section>
 </main>
}

export function ScreenSetting(){
 const state=useLock();
 const [editing,edit]=useState(false);
 if(!state||!api?.screenLock)return null;
 return <section className="settings-card nx-protection" id="settings-pin">
  <h2><Icon name="lock" size={20}/> Блокировка Nexus</h2>
  <p className="muted">{state.enabled?'При запуске, блокировке Windows и переходе в сон потребуется PIN. Для быстрой блокировки нажмите Ctrl + L.':
  'PIN из шести цифр защищает приложение на этом компьютере. Храните код в надёжном месте. Восстановить его через почту нельзя.'}</p>
  {editing?<><PinForm action={state.enabled?'disable':'enable'} wait={state.wait} onDone={()=>edit(false)}/>
   <button className="secondary wide" onClick={()=>edit(false)}>Отмена</button></>:
   <button className="secondary wide" onClick={()=>edit(true)}>{state.enabled?'Отключить PIN-код':'Задать PIN-код'}</button>}
 </section>
}
