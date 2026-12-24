import {useEffect,useRef,useState,type CSSProperties} from 'react';
import {Icon} from './icons';
import type {ChatAppearance,NexusClient} from './client';
import {builtInThemes,wallpapers,themeVariables,color,mix,luminance,type NexusTheme} from './themes';
import './chat-appearance.css';
import {makeLocalWallpaper,validWallpaperPhoto} from './localWallpaper';

export const DEFAULT_CHAT_APPEARANCE:ChatAppearance={presetId:null,dim:0,incoming:null,outgoing:null,outgoingEnd:null};
const outgoingPresets=[['Индиго',0x4F46E5],['Океан',0x0B72CC],['Изумруд',0x0F8F66],['Слива',0x6D4AE0],['Графит',0x3E4652],['Песок',0xE8D9B5]] as const;
const incomingPresets=[['Снег',0xFFFFFF],['Сталь',0xE7EDF6],['Тёплый',0xF6EFE3],['Ночной',0x222833],['Глубокий',0x18202C],['Шалфей',0xE3EFE6]] as const;
function foreground(a:number,b=a){const samples=Array.from({length:33},(_,i)=>luminance(mix(a,b,i/32)));const black=Math.min(...samples.map(v=>(v+.05)/.05)),white=Math.min(...samples.map(v=>1.05/(v+.05)));return{hex:black>=white?'#000000':'#ffffff',contrast:Math.max(black,white)}}
function validate(x:ChatAppearance|null):ChatAppearance|null{
 if(x===null)return null;
 if(!x||typeof x!=='object'||![5,6].includes(Object.keys(x).length)||Object.keys(DEFAULT_CHAT_APPEARANCE).some(k=>!Object.hasOwn(x,k))||Object.keys(x).some(k=>k!=='photo'&&!Object.hasOwn(DEFAULT_CHAT_APPEARANCE,k))||x.photo!==undefined&&(!validWallpaperPhoto(x.photo)||x.presetId!==null)||!(x.presetId===null||wallpapers.some(w=>w.id===x.presetId))||!Number.isFinite(x.dim)||x.dim<0||x.dim>.7||![x.incoming,x.outgoing,x.outgoingEnd].every(v=>v===null||Number.isInteger(v)&&v>=0&&v<=0xffffff)||x.outgoingEnd!==null&&(x.outgoing===null||foreground(x.outgoing,x.outgoingEnd).contrast<4.5))throw Error('Некорректное оформление чата или контраст градиента ниже 4,5:1');
 return {...x,outgoingEnd:x.outgoingEnd===x.outgoing?null:x.outgoingEnd};
}
export function chatAppearanceStyle(config:ChatAppearance|null,theme:NexusTheme|null,dark:boolean,globalWallpaper:string):CSSProperties{
 if(!config)return{};
 try{validate(config)}catch{return{}}
 const style:Record<string,string>={};
 if(config.photo){style['--chat-wallpaper']=`linear-gradient(rgba(0,0,0,${config.dim}),rgba(0,0,0,${config.dim})),url("${config.photo}")`;style['--chat-wallpaper-size']='auto,cover';style['--chat-wallpaper-position']='center';}
 else if(config.presetId!==null||config.dim>0){
  const base=themeVariables(theme||builtInThemes[0],dark,config.presetId||globalWallpaper) as Record<string,string>;
  style['--chat-wallpaper']=`linear-gradient(rgba(0,0,0,${config.dim}),rgba(0,0,0,${config.dim})),${base['--wallpaperPattern']}`;
  style['--chat-wallpaper-size']=`auto,${base['--wallpaperSize']||'auto'}`;
 }
 if(config.incoming!==null){style['--chat-incoming']=color(config.incoming);style['--chat-incoming-text']=foreground(config.incoming).hex}
 if(config.outgoing!==null){style['--chat-outgoing']=config.outgoingEnd!==null?`linear-gradient(135deg,${color(config.outgoing)},${color(config.outgoingEnd)})`:color(config.outgoing);style['--chat-outgoing-text']=foreground(config.outgoing,config.outgoingEnd??config.outgoing).hex}
 return style as CSSProperties;
}
export function chatAppearanceClasses(config:ChatAppearance|null){if(!config)return'';return [config.photo||config.presetId!==null||config.dim>0?'nx-chat-wallpaper':'',config.photo?'nx-chat-photo':'',config.incoming!==null?'nx-chat-incoming':'',config.outgoing!==null?'nx-chat-outgoing':''].filter(Boolean).join(' ')}
// Binding by current account *and* chat prevents one asynchronous response
// from briefly applying a different chat's private appearance.
export function useChatAppearance(client:NexusClient|undefined|null,accountId:string|undefined,chatId:string|undefined,enabled:boolean){
 const key=enabled&&accountId&&chatId&&typeof client?.getChatAppearance==='function'&&typeof client?.setChatAppearance==='function'?accountId+'|'+chatId:'';
 const latest=useRef(key);latest.current=key;
 const [stored,setStored]=useState<{key:string;value:ChatAppearance|null;error:string;loaded:boolean}>({key:'',value:null,error:'',loaded:false});
 useEffect(()=>{if(!key||!client||!chatId)return;let alive=true;setStored({key,value:null,error:'',loaded:false});void client.getChatAppearance(chatId).then(value=>{if(alive&&latest.current===key)setStored({key,value:validate(value),error:'',loaded:true})}).catch(e=>{if(alive&&latest.current===key)setStored({key,value:null,error:e instanceof Error?e.message:String(e),loaded:true})});return()=>{alive=false}},[key,client,chatId]);
 const current=stored.key===key&&key?stored:{key,value:null,error:'',loaded:false};
 async function save(next:ChatAppearance|null){if(!key||!client||!chatId||latest.current!==key)throw Error('Переписка изменилась');const value=validate(await client.setChatAppearance(chatId,validate(next)));if(latest.current===key)setStored({key,value,error:'',loaded:true});return value}
 return {available:!!key,config:current.value,error:current.error,loaded:current.loaded,save};
}
// Non-selecting chat preview: use the *local-only* IPC and never call the
// normal remote membership lookup. A missing/corrupt local preference leaves
// the default appearance; it does not fetch or mark anything read.
export function usePreviewChatAppearance(client:NexusClient|undefined|null,accountId:string|undefined,chatId:string|undefined,enabled:boolean){
 const key=enabled&&accountId&&chatId&&typeof client?.getLocalChatAppearance==='function'?accountId+'|'+chatId:'';
 const latest=useRef(key);latest.current=key;
 const [stored,setStored]=useState<{key:string;value:ChatAppearance|null}>({key:'',value:null});
 useEffect(()=>{if(!key||!client||!chatId)return;let alive=true;setStored({key,value:null});void client.getLocalChatAppearance(chatId).then(value=>{if(alive&&latest.current===key)setStored({key,value:validate(value)})}).catch(()=>{});return()=>{alive=false}},[key,client,chatId]);
 return key&&stored.key===key?stored.value:null;
}
export function ChatAppearancePanel({title,theme,dark,globalWallpaper,value,initialError='',onClose,onSave}:{title:string;theme:NexusTheme|null;dark:boolean;globalWallpaper:string;value:ChatAppearance|null;initialError?:string;onClose:()=>void;onSave:(value:ChatAppearance|null)=>Promise<unknown>}){
 const [draft,setDraft]=useState<ChatAppearance>({...DEFAULT_CHAT_APPEARANCE,...value}),[busy,setBusy]=useState(false),[error,setError]=useState(''),[imageBusy,setImageBusy]=useState(false);
 const patch=(p:Partial<ChatAppearance>)=>{setDraft(v=>({...v,...p}));setError('')};
 function preset(id:string|null){setDraft(v=>{const {photo,...rest}=v;return {...rest,presetId:id}});setError('')}
 async function pick(file?:File){if(!file)return;setImageBusy(true);setError('');try{const photo=await makeLocalWallpaper(file);patch({photo,presetId:null})}catch(e){setError(e instanceof Error?e.message:String(e))}finally{setImageBusy(false)}}
 const base=theme??builtInThemes[0],tone=dark?base.dark:base.light;
 const contrast=draft.outgoing!==null?foreground(draft.outgoing,draft.outgoingEnd??draft.outgoing).contrast:null,invalid=contrast!==null&&contrast<4.5;
 async function save(next:ChatAppearance|null){setBusy(true);setError('');try{await onSave(validate(next));onClose()}catch(e){setError(e instanceof Error?e.message:String(e));setBusy(false)}}
 const previewStyle={...themeVariables(base,dark,globalWallpaper),...chatAppearanceStyle(draft,base,dark,globalWallpaper)} as CSSProperties;
 return <div className="modal-backdrop" onClick={()=>!busy&&onClose()}><section role="dialog" aria-modal="true" aria-label="Оформление чата" className="modal-card nx-chat-style-panel" onClick={e=>e.stopPropagation()}>
 <div className="modal-head"><div><h2>Оформление чата</h2><p className="muted">{title}</p></div><button className="icon-btn" disabled={busy} aria-label="Закрыть оформление чата" onClick={onClose}><Icon name="close"/></button></div>
 <p className="muted">Обои и цвета видны только вам на этом устройстве. Сервер и собеседник их не получат.</p>{initialError&&<p role="alert" className="alert">Не удалось загрузить локальное оформление: {initialError}</p>}
 <div className={`nx-chat-style-preview ${chatAppearanceClasses(draft)}`} style={previewStyle}><div className="message-row in"><div className="bubble">Привет! Как тебе оформление?<div className="message-meta">12:30</div></div></div><div className="message-row out"><div className="bubble">Теперь это мой любимый чат ✨<div className="message-meta">12:31 <Icon name="double" size={14}/></div></div></div></div>
 <h3>Обои</h3><div className="nx-chat-wallpaper-grid"><button className={draft.presetId===null&&!draft.photo?'chosen':''} aria-label="Обои темы" aria-pressed={draft.presetId===null&&!draft.photo} disabled={imageBusy} onClick={()=>preset(null)}><div style={{background:'var(--field)'}}><Icon name="palette" size={22}/></div><span>Из темы</span></button>{wallpapers.map(w=>{const style=themeVariables(base,dark,w.id) as Record<string,string>;return <button key={w.id} className={draft.presetId===w.id?'chosen':''} aria-pressed={draft.presetId===w.id} aria-label={`Обои чата ${w.title}`} disabled={imageBusy} onClick={()=>preset(w.id)}><div style={{backgroundImage:style['--wallpaperPattern'],backgroundSize:style['--wallpaperSize']}}/ ><span>{w.title}</span></button>})}</div>
 <label className="secondary">Фото из файла<input type="file" aria-label="Фото для обоев чата" accept="image/jpeg,image/png,image/webp" disabled={busy||imageBusy} onChange={e=>{void pick(e.target.files?.[0]);e.target.value=''}}/></label>{draft.photo&&<button className="secondary" disabled={busy||imageBusy} onClick={()=>preset(null)}>Убрать фото</button>}<p className="muted">Фото сохраняется в закрытом локальном хранилище чата, без метаданных исходного файла.</p>
 <label className="nx-style-dim">Затемнение <b>{Math.round(draft.dim*100)}%</b><input type="range" min="0" max=".7" step=".05" value={draft.dim} onChange={e=>patch({dim:Number(e.target.value)})} aria-label="Затемнение обоев"/></label>
 <ColorPicker title="Исходящие сообщения" value={draft.outgoing} themeColor={tone.bubbleOut} options={outgoingPresets} onChange={outgoing=>patch({outgoing,outgoingEnd:outgoing===null?null:draft.outgoingEnd})}/>
 {draft.outgoing!==null&&<div className="nx-gradient-controls"><label><input type="checkbox" checked={draft.outgoingEnd!==null} onChange={e=>patch({outgoingEnd:e.target.checked?draft.outgoing:null})}/> Градиент исходящих</label>{draft.outgoingEnd!==null&&<label>Второй цвет <input aria-label="Второй цвет исходящих" type="color" value={color(draft.outgoingEnd)} onChange={e=>patch({outgoingEnd:Number.parseInt(e.target.value.slice(1),16)})}/></label>}</div>}
 <ColorPicker title="Входящие сообщения" value={draft.incoming} themeColor={tone.bubbleIn} options={incomingPresets} onChange={incoming=>patch({incoming})}/>
 {invalid&&<p role="alert" className="alert">Цвета градиента слишком разные по яркости. Контраст {contrast?.toFixed(2)}:1, необходимо не менее 4,5:1.</p>}{error&&<p role="alert" className="alert">{error}</p>}
 <div className="nx-chat-style-actions"><button className="secondary" disabled={busy||imageBusy||!!initialError} onClick={()=>void save(null)}>Вернуть оформление темы</button><button className="primary" disabled={busy||imageBusy||invalid||!!initialError} onClick={()=>void save(draft)}>{busy?'Сохранение…':'Применить к этому чату'}</button></div>
 </section></div>
}
function ColorPicker({title,value,themeColor,options,onChange}:{title:string;value:number|null;themeColor:number;options:readonly (readonly [string,number])[];onChange:(value:number|null)=>void}){return <div className="nx-bubble-picker"><h3>{title}</h3><div className="nx-color-row"><button className={value===null?'chosen':''} aria-label={`${title}: из темы`} title="Из темы" aria-pressed={value===null} onClick={()=>onChange(null)}><span className="nx-color-default"><Icon name="palette" size={19}/></span></button>{options.map(([label,hex])=><button key={hex} title={label} aria-label={`${title}: ${label}`} aria-pressed={value===hex} className={value===hex?'chosen':''} onClick={()=>onChange(hex)}><span style={{background:color(hex),color:foreground(hex).hex}}>{value===hex&&<Icon name="check" size={17}/>}</span></button>)}<label title="Свой цвет" className="nx-custom-color"><span><Icon name="plus" size={19}/></span><input aria-label={`${title}: свой цвет`} type="color" value={color(value??themeColor)} onChange={e=>onChange(Number.parseInt(e.target.value.slice(1),16))}/></label></div></div>}
