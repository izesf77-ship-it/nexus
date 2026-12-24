import {useEffect,useRef,useState} from 'react';
import {Icon} from './icons';
import type {Media} from './client';
import {claimAttachmentPlayback,releaseAttachmentPlayback,beginAttachmentPlaybackRequest,isCurrentAttachmentPlaybackRequest} from './VoicePlayer';
import './inline-video-note.css';
const rates=[1,1.5,2] as const;
type Rate=(typeof rates)[number];
const safeFormats=['video/mp4','video/webm','video/quicktime'];
export function InlineVideoNote({media,onDownload}:{media:Media;onDownload:()=>Promise<{name:string;mime:string;bytes:Uint8Array}>}){
 const ref=useRef<HTMLVideoElement>(null),alive=useRef(false),urlRef=useRef(''),pending=useRef(false);
 const [busy,setBusy]=useState(false),[playing,setPlaying]=useState(false),[error,setError]=useState(''),[rate,setRate]=useState<Rate>(1),[progress,setProgress]=useState(0),[total,setTotal]=useState(media.duration||0),[ready,setReady]=useState(false);
 useEffect(()=>{alive.current=true;const element=ref.current;return()=>{alive.current=false;releaseAttachmentPlayback(element);element?.removeAttribute('src');if(urlRef.current)URL.revokeObjectURL(urlRef.current);urlRef.current=''}},[]);
 async function toggle(){
  const video=ref.current;if(!video||pending.current)return;
  if(!video.paused){video.pause();return}
  const request=beginAttachmentPlaybackRequest();pending.current=true;setBusy(true);setError('');
  try{
   if(!urlRef.current){const file=await onDownload();if(!alive.current)return;if(!safeFormats.includes(file.mime)||file.bytes.byteLength<1||file.bytes.byteLength>32*1024*1024)throw Error('Неподдерживаемый формат видеокружка');urlRef.current=URL.createObjectURL(new Blob([Uint8Array.from(file.bytes)],{type:file.mime}));video.src=urlRef.current;setReady(true)}
   if(!alive.current||!isCurrentAttachmentPlaybackRequest(request))return;
   video.playbackRate=rate;claimAttachmentPlayback(video);
   await video.play();
  }catch(e){if(alive.current)setError(e instanceof Error?e.message:String(e));releaseAttachmentPlayback(video)}
  finally{pending.current=false;if(alive.current)setBusy(false)}
 }
 function update(){const e=ref.current;if(!e)return;const d=Number.isFinite(e.duration)&&e.duration>0?e.duration:media.duration||0;setTotal(d);setProgress(e.currentTime)}
 function seek(n:number){const e=ref.current;if(e&&ready&&Number.isFinite(n))e.currentTime=Math.max(0,Math.min(total,n));}
 function speed(){const next=rates[(rates.indexOf(rate)+1)%rates.length];setRate(next);if(ref.current)ref.current.playbackRate=next}
 return <div className="inline-video-note">
  <div className="inline-video-circle"><video ref={ref} playsInline preload="none" aria-label="Видеокружок" onLoadedMetadata={update} onTimeUpdate={update} onPlay={()=>{setPlaying(true);if(ref.current)claimAttachmentPlayback(ref.current)}} onPause={()=>setPlaying(false)} onEnded={()=>{setPlaying(false);releaseAttachmentPlayback(ref.current)}}/><button type="button" className={'circle-play '+(playing?'is-playing':'')} disabled={busy} onClick={()=>void toggle()} aria-label={playing?'Пауза видеокружка':'Воспроизвести видеокружок'}>{busy?'…':<Icon name={playing?'pause':'play'} size={24}/>}</button></div>
  <div className="inline-video-controls"><small>{Math.floor(progress)} / {Math.round(total)} с</small><input type="range" min={0} max={total||1} step={.05} value={Math.min(progress,total||1)} disabled={!ready} aria-label="Позиция видеокружка" onChange={e=>seek(Number(e.target.value))}/><button type="button" onClick={speed} aria-label="Скорость видеокружка">{rate}×</button></div>
  {ready&&<button type="button" className="text-button" onClick={()=>{const a=document.createElement('a');a.href=urlRef.current;a.download=(media.name||'video.mp4').replace(/[\\/\x00-\x1f]/g,'_').slice(0,200);document.body.appendChild(a);a.click();a.remove()}}>Сохранить видео</button>}
  {error&&<small role="alert" className="attachment-error">{error}</small>}
 </div>
}
