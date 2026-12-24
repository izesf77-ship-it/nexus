import {useEffect,useRef,useState} from 'react';
import {Icon} from './icons';
import type {Message,NexusClient} from './client';
import {claimAttachmentPlayback,releaseAttachmentPlayback} from './VoicePlayer';
import './shared-media-gallery.css';
const photoMime=new Set(['image/png','image/jpeg','image/webp','image/gif']);
const videoMime=new Set(['video/mp4','video/webm','video/quicktime']);
export function GalleryViewer({client,message,onClose}:{client:NexusClient;message:Message;onClose:()=>void}){
 const media=message.media!,isPhoto=media.kind==='photo';
 const [url,setUrl]=useState(''),[error,setError]=useState(''),[attempt,setAttempt]=useState(0),[zoom,setZoom]=useState(1);
 const video=useRef<HTMLVideoElement>(null),playing=useRef<HTMLVideoElement|null>(null),close=useRef<HTMLButtonElement>(null),dialog=useRef<HTMLElement>(null);
 useEffect(()=>{const original=document.activeElement as HTMLElement|null;close.current?.focus();return()=>original?.focus()},[]);
 useEffect(()=>{
  let active=true,owned='';setUrl('');setError('');
  // This component is mounted only by an explicit selected tile click.
  // Main process verifies scoped cached metadata and decrypts one attachment.
  void client.downloadAttachment(message.chatId,message.id).then(file=>{
   if(!active)return;
   if(!(isPhoto?photoMime:videoMime).has(file.mime)||file.bytes.byteLength<1||file.bytes.byteLength>32*1024*1024)throw Error('Неподдерживаемый тип медиа');
   owned=URL.createObjectURL(new Blob([Uint8Array.from(file.bytes)],{type:file.mime}));setUrl(owned)
  }).catch(e=>{if(active)setError(e instanceof Error?e.message:String(e))});
  return()=>{active=false;releaseAttachmentPlayback(playing.current);playing.current=null;if(owned)URL.revokeObjectURL(owned)}
 },[client,message.chatId,message.id,isPhoto,attempt]);
 function save(){if(!url)return;const a=document.createElement('a');a.href=url;a.download=(media.name||'nexus-media').replace(/[\\/\x00-\x1f]/g,'_').slice(0,200);document.body.appendChild(a);a.click();a.remove()}
 return <div className="modal-backdrop gallery-viewer-backdrop"><section ref={dialog} className="modal-card gallery-viewer" role="dialog" aria-modal="true" aria-label="Просмотр медиа" onKeyDown={e=>{if(e.key==='Escape'){e.preventDefault();e.stopPropagation();onClose()}else if(e.key==='Tab'){const focus=dialog.current?.querySelectorAll<HTMLElement>('button:not([disabled]),input:not([disabled]),video[controls]');if(!focus?.length)return;const first=focus[0],last=focus[focus.length-1];if(e.shiftKey&&document.activeElement===first){e.preventDefault();last.focus()}else if(!e.shiftKey&&document.activeElement===last){e.preventDefault();first.focus()}}}}>
  <div className="modal-head"><h2>{media.name||'Просмотр'}</h2><button ref={close} className="icon-btn" aria-label="Закрыть просмотр" onClick={onClose}><Icon name="close"/></button></div>
  {!url&&!error?<div className="gallery-viewer-status" role="status">Проверка и расшифровка…</div>:error?<div className="gallery-viewer-status"><p role="alert" className="alert">{error}</p><button className="secondary" onClick={()=>setAttempt(a=>a+1)}>Повторить</button></div>:isPhoto?<div className="gallery-photo-stage"><img src={url} alt={media.name||'Фото'} style={{width:zoom>1?`${zoom*100}%`:'100%',maxHeight:zoom>1?'none':'62vh'}}/></div>:<video ref={video} className="gallery-full-video" controls preload="metadata" playsInline src={url} onPlay={e=>{playing.current=e.currentTarget;claimAttachmentPlayback(e.currentTarget)}} onError={()=>{releaseAttachmentPlayback(playing.current);playing.current=null;setError('Не удалось воспроизвести видео')}}/>}
  {url&&!error&&<div className="gallery-viewer-actions">{isPhoto&&<label>Масштаб <input type="range" min={1} max={3} step={.25} value={zoom} onChange={e=>setZoom(Number(e.target.value))} aria-label="Масштаб изображения"/></label>}<button className="secondary" onClick={save}><Icon name="download" size={18}/>Сохранить</button></div>}
 </section></div>
}
