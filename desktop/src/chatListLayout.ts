import {useEffect,useRef,useState,type CSSProperties,type KeyboardEvent,type PointerEvent} from 'react';

// The preference only controls this device's layout. Never sync it to a
// mobile client's appearance or chat state.
const STORAGE_KEY='nexus-desktop-chat-list-layout';
export const COMPACT_CHAT_LIST_WIDTH=82;
export const EXPANDED_CHAT_LIST_MIN=240;
export const EXPANDED_CHAT_LIST_MAX=520;
const COLLAPSE_THRESHOLD=180;
type Preference={collapsed:boolean;width:number|null};
const defaultPreference:Preference={collapsed:false,width:null};
export function readChatListPreference():Preference{
  try {
    const saved:unknown=JSON.parse(localStorage.getItem(STORAGE_KEY)||'null');
    if(saved&&typeof saved==='object'&&'collapsed' in saved&&typeof saved.collapsed==='boolean'&&'width' in saved){
      const width=saved.width;
      if(width===null||(typeof width==='number'&&Number.isInteger(width)&&width>=EXPANDED_CHAT_LIST_MIN&&width<=EXPANDED_CHAT_LIST_MAX))return {collapsed:saved.collapsed,width};
    }
  } catch {/* malformed or unavailable cosmetic preference */}
  return defaultPreference;
}
function dimensions(viewport:number,details:boolean){
  const rail=viewport>1120?80:viewport>900?72:66;
  const detailWidth=details&&viewport>900?(viewport>1120?260:220):0;
  const defaultWidth=viewport>1120?(details?310:340):viewport>900?(details?250:290):260;
  // Preserve breathing room for the conversation and leave the existing
  // right-hand overlay behavior intact below 901 CSS pixels.
  const contentMinimum=viewport>1120?330:300;
  return {defaultWidth,maximum:Math.max(EXPANDED_CHAT_LIST_MIN,Math.min(EXPANDED_CHAT_LIST_MAX,Math.floor(viewport-rail-detailWidth-contentMinimum)))};
}
const clamp=(value:number,min:number,max:number)=>Math.max(min,Math.min(max,Math.round(value)));
export function useChatListLayout(details:boolean){
  const [preference,setPreference]=useState(readChatListPreference);
  const [viewport,setViewport]=useState(()=>window.innerWidth);
  const [dragging,setDragging]=useState(false);
  const drag=useRef<{pointerId:number;startX:number;startWidth:number;before:Preference}|null>(null);
  const current=useRef(preference);current.current=preference;

  useEffect(()=>{
    const update=()=>setViewport(window.innerWidth);
    window.addEventListener('resize',update);
    return()=>window.removeEventListener('resize',update);
  },[]);
  useEffect(()=>{
    if(!dragging)try{localStorage.setItem(STORAGE_KEY,JSON.stringify(preference))}catch{/* cosmetic preference only */}
  },[preference,dragging]);

  const desktop=viewport>670;
  const {defaultWidth,maximum}=dimensions(viewport,details);
  const collapsed=desktop&&preference.collapsed;
  const width=collapsed?COMPACT_CHAT_LIST_WIDTH:clamp(preference.width??defaultWidth,EXPANDED_CHAT_LIST_MIN,maximum);
  function expand(){setPreference(p=>({...p,collapsed:false}))}
  function toggle(){setPreference(p=>({...p,collapsed:!p.collapsed}))}
  function resize(value:number,rememberWidth:number|null=preference.width){
    setPreference(value<COLLAPSE_THRESHOLD?
      {collapsed:true,width:rememberWidth}:
      {collapsed:false,width:clamp(value,EXPANDED_CHAT_LIST_MIN,maximum)});
  }
  function pointerDown(e:PointerEvent<HTMLDivElement>){
    if(!desktop||e.button!==0||!e.isPrimary)return;
    e.preventDefault();
    e.currentTarget.focus({preventScroll:true});
    e.currentTarget.setPointerCapture(e.pointerId);
    drag.current={pointerId:e.pointerId,startX:e.clientX,startWidth:width,before:current.current};
    setDragging(true);
  }
  function pointerMove(e:PointerEvent<HTMLDivElement>){
    const d=drag.current;if(!d||d.pointerId!==e.pointerId)return;
    const delta=e.clientX-d.startX;
    if(Math.abs(delta)<3)return;
    resize(d.startWidth+delta,d.before.width);
  }
  function pointerEnd(e:PointerEvent<HTMLDivElement>){
    const d=drag.current;if(!d||d.pointerId!==e.pointerId)return;
    drag.current=null;
    if(e.type==='pointercancel')setPreference(d.before);
    setDragging(false);
  }
  function keyDown(e:KeyboardEvent<HTMLDivElement>){
    switch(e.key){
      case 'Enter':case ' ':toggle();break;
      case 'Home':setPreference(p=>({...p,collapsed:true}));break;
      case 'End':resize(maximum);break;
      case 'ArrowLeft':if(!collapsed)resize(width<=EXPANDED_CHAT_LIST_MIN?COMPACT_CHAT_LIST_WIDTH:Math.max(EXPANDED_CHAT_LIST_MIN,width-24));break;
      case 'ArrowRight':if(collapsed)expand();else resize(width+24);break;
      default:return;
    }
    e.preventDefault();
  }
  const style={'--chat-list-width':width+'px'} as CSSProperties;
  return {
    collapsed,desktop,dragging,style,expand,toggle,
    separator:{
      role:'separator' as const,tabIndex:desktop?0:-1,
      'aria-label':'Ширина списка чатов',
      'aria-controls':'chat-list-pane',
      'aria-orientation':'vertical' as const,
      'aria-valuemin':COMPACT_CHAT_LIST_WIDTH,'aria-valuemax':maximum,'aria-valuenow':width,
      'aria-valuetext':collapsed?'Только аватарки':`${width} пикселей`,
      title:'Потяните для изменения ширины • Двойной щелчок — свернуть или развернуть',
      onPointerDown:pointerDown,onPointerMove:pointerMove,onPointerUp:pointerEnd,onPointerCancel:pointerEnd,onLostPointerCapture:pointerEnd,
      onKeyDown:keyDown,onDoubleClick:toggle,
    },
  };
}
