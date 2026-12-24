import {useEffect,useState} from 'react';
import {SettingsIconTile} from './SettingsIndex';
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
export function DiagnosticsSnapshot({authenticated,cryptoReady,preview}:{authenticated:boolean;cryptoReady:boolean;preview:boolean}){
 const snapshot={schema:1,client:'Nexus Desktop',platform:navigator.platform.slice(0,40),mode:preview?'demo':authenticated?'signed-in':'signed-out',cryptoReady:cryptoReady===true};
 const [notice,setNotice]=useState('');
 function download(){const blob=new Blob([JSON.stringify(snapshot,null,2)],{type:'application/json'}),url=URL.createObjectURL(blob),a=document.createElement('a');a.href=url;a.download='nexus-diagnostics.json';a.click();setTimeout(()=>URL.revokeObjectURL(url),2000);setNotice('Файл подготовлен.')}
 return <section className="settings-card" id="settings-diagnostics"><h2>Диагностика</h2><p className="muted">Локальный снимок состояния приложения: платформа, режим и доступность криптографии. Не содержит сообщений, аккаунта, ключей, паролей, токенов, сетевых адресов или журналов.</p><div className="setting-row"><div className="setting-copy"><b>Криптографическое ядро</b><span>{snapshot.cryptoReady?'Доступно':'Не активно'}</span></div></div><button className="secondary wide" onClick={download}>Сохранить безопасный снимок диагностики</button>{notice&&<p role="status">{notice}</p>}</section>
}
