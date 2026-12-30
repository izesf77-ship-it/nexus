import {useLayoutEffect,useRef,useState,type RefObject} from 'react';
import type {Message} from './client';

export function useReader(feed:RefObject<HTMLDivElement|null>,follow:RefObject<boolean>,
  owner:string|undefined,chat:string|null,rows:Message[],unread:number,search:boolean){
 const memory=useRef(new Map<string,{top:number,count:number,tail?:string}>());
 const opened=useRef(false);
 const last=useRef<string|undefined>(undefined);
 const [away,setAway]=useState(false),[count,setCount]=useState(0);
 const frame=useRef<number|null>(null);
 const tail=rows.at(-1);
 useLayoutEffect(()=>{memory.current.clear()},[owner]);
 useLayoutEffect(()=>{
   opened.current=false;follow.current=true;last.current=undefined;
   setAway(false);setCount(0);
 },[chat,owner,search]);
 function track(){
   const el=feed.current;
   if(!el||!chat||!opened.current||search||frame.current!==null)return;
   const near=el.scrollHeight-el.scrollTop-el.clientHeight<48;
   follow.current=near;setAway(!near);
   if(near){memory.current.delete(chat);setCount(0)}
   else memory.current.set(chat,{top:el.scrollTop,count,tail:last.current});
 }
 function cancel(){
   if(frame.current!==null)cancelAnimationFrame(frame.current);
   frame.current=null;
 }
 useLayoutEffect(()=>{
   const el=feed.current;
   function interrupt(){if(frame.current!==null){cancel();track()}}
   el?.addEventListener('pointerdown',interrupt);
   el?.addEventListener('wheel',interrupt,{passive:true});
   el?.addEventListener('keydown',interrupt);
   return ()=>{
     cancel();
     el?.removeEventListener('pointerdown',interrupt);
     el?.removeEventListener('wheel',interrupt);
     el?.removeEventListener('keydown',interrupt);
   };
 },[owner,chat,search]);
 function bottom(){
   const el=feed.current;if(!el)return;
   cancel();
   // Interrupt smooth scrolling. Do not clear the badge until we're at
   // the actual end across multiple frames, even if the first jump is lost.
   const deadline=performance.now()+1200;
   let arrived:number|undefined;
   function settle(now:number){
     if(!el||feed.current!==el){cancel();return}
     if(el.scrollHeight-el.scrollTop-el.clientHeight>1){
       arrived=undefined;
       if(now<deadline)el.scrollTo({top:el.scrollHeight,behavior:'instant'});
     }else arrived??=now;
     if(now>=deadline||(arrived!==undefined&&now-arrived>=100)){
       frame.current=null;
       if(arrived!==undefined)track();
       return;
     }
     frame.current=requestAnimationFrame(settle);
   }
   settle(performance.now());
 }
 useLayoutEffect(()=>{
   const el=feed.current;
   if(!el||!chat||search||tail?.chatId!==chat)return;
   const previous=memory.current.get(chat);
   const idx=rows.findIndex(m=>m.id===(opened.current?last.current:previous?.tail));
   const added=idx<0?0:rows.slice(idx+1).filter(m=>!m.mine&&!m.deletedAt).length;
   last.current=tail.id;
   if(!opened.current){
     opened.current=true;
     const incoming=rows.filter(m=>!m.mine&&!m.deletedAt);
     const target=unread>0?incoming[Math.max(0,incoming.length-unread)]?.id:null;
     const row=target&&Array.from(el.querySelectorAll<HTMLElement>('[data-message-id]')).find(r=>r.dataset.messageId===target);
     if(previous&&idx>=0)el.scrollTop=previous.top;
     else if(row)row.scrollIntoView({block:'start'});
     else el.scrollTop=el.scrollHeight;
     track();
     if(!follow.current)setCount(previous&&idx>=0?previous.count+added:Math.min(incoming.length,unread));
   }else if(follow.current){el.scrollTop=el.scrollHeight;track()}
   else if(added)setCount(c=>c+added);
 },[chat,tail?.id,search,owner]);
 useLayoutEffect(()=>{if(away)track()},[away,count,tail?.id]);
 return {track,bottom,away,count,cancel};
}
