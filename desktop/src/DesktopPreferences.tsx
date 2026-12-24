import {useEffect,useState} from 'react';
import {SettingsIconTile} from './SettingsIndex';
import type {LocalDiagnostics,NexusClient} from './client';
import './desktop-preferences.css';

type Scale=0.9|1|1.15;
type AppearancePrefs={scale:Scale;animations:boolean};
const key='nexus-desktop-ui-v1';
function load():AppearancePrefs{
 try{const x=JSON.parse(localStorage.getItem(key)||'null');if(x&&[.9,1,1.15].includes(x.scale)&&typeof x.animations==='boolean')return x}catch{}
 return{scale:1,animations:true}
}
export function useDesktopPreferences(){
 const [value,setValue]=useState(load);
 useEffect(()=>{try{localStorage.setItem(key,JSON.stringify(value))}catch{}},[value]);
 return {value,setValue};
}
export function DesktopPreferences({value,setValue}:{value:AppearancePrefs;setValue:(v:AppearancePrefs)=>void}){
 return <section className="settings-card" id="settings-display"><h2>Размер текста и анимации</h2>
  <div className="setting-row"><SettingsIconTile name="textsize" tone="blue"/><div className="setting-copy"><b>Размер текста</b><span>Только на этом компьютере</span></div></div>
  <div className="theme-modes" role="group" aria-label="Размер текста">{([.9,1,1.15] as const).map((scale,i)=><button key={scale} aria-pressed={value.scale===scale} className={value.scale===scale?'active':''} onClick={()=>setValue({...value,scale})}>{['Меньше','Стандарт','Больше'][i]}</button>)}</div>
  <div className="setting-row"><SettingsIconTile name="sparkle" tone="purple"/><div className="setting-copy"><b>Анимации</b><span>Плавные переходы; системный режим уменьшения движения всегда учитывается.</span></div><button role="switch" aria-label="Анимации" aria-checked={value.animations} className={'setting-switch '+(value.animations?'on':'')} onClick={()=>setValue({...value,animations:!value.animations})}><span/></button></div>
 </section>
}
function cleanDiagnostics(x:LocalDiagnostics):LocalDiagnostics {
 const ver=(v:unknown)=>typeof v==='string'&&v.length<=80&&/^[0-9A-Za-z.+_-]+$/.test(v)?v:null;
 const fact=(v:unknown)=>typeof v==='boolean'?v:null;
 return {schema:2,client:'Nexus Desktop',version:ver(x?.version),packaged:fact(x?.packaged),
 platform:['win32','darwin','linux'].includes(x?.platform)?x.platform:'other',architecture:['x64','arm64','ia32','arm'].includes(x?.architecture)?x.architecture:'other',
 runtime:{electron:ver(x?.runtime?.electron),chromium:ver(x?.runtime?.chromium),node:ver(x?.runtime?.node)},
 secureStorage:fact(x?.secureStorage),sidecarPresent:fact(x?.sidecarPresent),protocolRegistered:fact(x?.protocolRegistered)}
}
export function DiagnosticsSnapshot({client,authenticated,cryptoReady,preview}:{client?:NexusClient;authenticated:boolean;cryptoReady:boolean;preview:boolean}){
 const [native,setNative]=useState<LocalDiagnostics|null>(null),[notice,setNotice]=useState('');
 useEffect(()=>{let active=true;setNative(null);if(!preview&&client?.getDiagnosticsSnapshot)void client.getDiagnosticsSnapshot().then(value=>{if(active)setNative(cleanDiagnostics(value))}).catch(()=>{});return()=>{active=false}},[client,preview]);
 const snapshot={schema:2,client:'Nexus Desktop',mode:preview?'demo':authenticated?'signed-in':'signed-out',cryptoReady:cryptoReady===true,native};
 const label=(v:boolean|null|undefined)=>v===true?'Да':v===false?'Нет':'Не удалось проверить';
 function download(){const blob=new Blob([JSON.stringify(snapshot,null,2)],{type:'application/json'}),url=URL.createObjectURL(blob),a=document.createElement('a');a.href=url;a.download='nexus-diagnostics.json';a.click();setTimeout(()=>URL.revokeObjectURL(url),2000);setNotice('Файл подготовлен.')}
 return <section className="settings-card" id="settings-diagnostics"><h2>Диагностика</h2><p className="muted">Локальный снимок: режим, доступность криптографии, версия клиента и среды исполнения, наличие защищённого хранилища и локального модуля MLS. Не содержит сообщений, аккаунта, ключей, паролей, токенов, сетевых адресов, путей или журналов.</p>
 <div className="setting-row"><div className="setting-copy"><b>Криптографическое ядро</b><span>{snapshot.cryptoReady?'Доступно':'Не активно'}</span></div></div>
 {native?<dl className="diagnostic-facts"><dt>Версия клиента</dt><dd>{native.version??'Неизвестна'}</dd><dt>Платформа</dt><dd>{native.platform} / {native.architecture}</dd><dt>Оболочка</dt><dd>Electron {native.runtime.electron??'—'}</dd><dt>Chromium</dt><dd>{native.runtime.chromium??'—'}</dd><dt>Node.js</dt><dd>{native.runtime.node??'—'}</dd><dt>Упакованное приложение</dt><dd>{label(native.packaged)}</dd><dt>Защищённое хранилище ОС</dt><dd>{label(native.secureStorage)}</dd><dt>Файл локального модуля MLS присутствует</dt><dd>{label(native.sidecarPresent)}</dd><dt>Обработчик nexus:// зарегистрирован</dt><dd>{label(native.protocolRegistered)}</dd></dl>:<p className="muted">Нативные сведения недоступны в демо или не получены.</p>}
 <button className="secondary wide" onClick={download}>Сохранить безопасный снимок диагностики</button>{notice&&<p role="status">{notice}</p>}</section>
}
