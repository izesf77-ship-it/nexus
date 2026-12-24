import {useEffect,useRef,useState} from 'react';
import type {Media} from './client';
import './voice-player.css';

const MAX_BYTES=32*1024*1024;
const AUDIO_MIMES=new Set(['audio/mp4','audio/m4a','audio/x-m4a','audio/wav','audio/x-wav','audio/mpeg','audio/aac','audio/ogg','audio/webm','audio/flac']);
const RATES=[1,1.5,2] as const;
type Rate=(typeof RATES)[number];
// Same exclusive-player and shared playback-rate behavior as NXVoicePlayer on iOS.
let activeAudio:HTMLAudioElement|null=null;
let genericPlayback:HTMLMediaElement|null=null;
let sharedRate:Rate=1;
let playbackIntent=0;
const playbackChanges=new EventTarget();
const notifyPlayback=()=>playbackChanges.dispatchEvent(new Event('change'));
function timeLabel(seconds:number){const s=Math.floor(Math.max(0,Number.isFinite(seconds)?seconds:0));return `${Math.floor(s/60)}:${String(s%60).padStart(2,'0')}`}
function boundedWaveform(waveform:Media['waveform']){
  if(!Array.isArray(waveform)||!waveform.length||waveform.length>512||![...waveform].every(n=>Number.isInteger(n)&&n>=0&&n<=256))return Array.from({length:28},()=>14);
  // Current iOS NXAudioBubbleLayout peaks into at most 28 display bars;
  // the original 48-bar descriptor is not altered.
  const count=Math.min(28,Math.max(12,waveform.length));
  const result=waveform.length<=count?[...Array(count-waveform.length).fill(14),...waveform]:Array.from({length:count},(_,i)=>Math.max(...waveform.slice(Math.floor(i*waveform.length/count),Math.max(Math.floor(i*waveform.length/count)+1,Math.floor((i+1)*waveform.length/count)))));
  return result.map(n=>Math.min(100,Math.max(10,n)));
}
export function claimAttachmentPlayback(element:HTMLMediaElement){playbackIntent++;activeAudio?.pause();activeAudio=null;notifyPlayback();if(genericPlayback&&genericPlayback!==element)genericPlayback.pause();genericPlayback=element}
export function releaseAttachmentPlayback(element:HTMLMediaElement|null){if(element&&genericPlayback===element){element.pause();genericPlayback=null}}
export function VoicePlayer({media,onDownload}:{media:Media;onDownload:()=>Promise<{name:string;mime:string;bytes:Uint8Array}>}){
  const audio=useRef<HTMLAudioElement>(null),ownedUrl=useRef(''),mounted=useRef(false),loadingRef=useRef(false);
  const [loading,setLoading]=useState(false),[ready,setReady]=useState(false),[active,setActive]=useState(false),[playing,setPlaying]=useState(false),[progress,setProgress]=useState(0),[elapsed,setElapsed]=useState(0),[duration,setDuration]=useState(media.duration||0),[rate,setRate]=useState<Rate>(sharedRate),[error,setError]=useState('');
  useEffect(()=>{
    mounted.current=true;
    const element=audio.current;
    const update=()=>{setActive(activeAudio===element);setRate(sharedRate)};playbackChanges.addEventListener('change',update);
    return()=>{mounted.current=false;playbackChanges.removeEventListener('change',update);if(activeAudio===element){activeAudio=null;notifyPlayback()}element?.pause();element?.removeAttribute('src');if(ownedUrl.current){URL.revokeObjectURL(ownedUrl.current);ownedUrl.current=''}};
  },[]);
  const bars=boundedWaveform(media.waveform);
  function refresh(){
    const a=audio.current;if(!a)return;
    const total=Number.isFinite(a.duration)&&a.duration>0?a.duration:media.duration||0;
    setDuration(total);setElapsed(a.currentTime);setProgress(total?Math.min(1,Math.max(0,a.currentTime/total)):0);
  }
  async function toggle(){
    const a=audio.current;if(!a||loadingRef.current)return;
    if(!a.paused){a.pause();return}
    const request=++playbackIntent;
    if(activeAudio&&activeAudio!==a)activeAudio.pause();
    genericPlayback?.pause();genericPlayback=null;
    setError('');
    try{
      if(!ownedUrl.current){
        loadingRef.current=true;setLoading(true);
        const file=await onDownload();
        if(!mounted.current)return;
        if(!AUDIO_MIMES.has(file.mime)||file.bytes.byteLength<1||file.bytes.byteLength>MAX_BYTES)throw Error('Неподдерживаемый формат голосового сообщения');
        ownedUrl.current=URL.createObjectURL(new Blob([Uint8Array.from(file.bytes)],{type:file.mime}));
        a.src=ownedUrl.current;setReady(true);
      }
      if(!mounted.current||request!==playbackIntent)return;
      activeAudio=a;a.playbackRate=sharedRate;notifyPlayback();
      if(a.ended)a.currentTime=0;
      await a.play();
      // A newer user click may occur while play() resolves.
      if(!mounted.current||request!==playbackIntent){a.pause();return}
    }catch(e){if(mounted.current&&request===playbackIntent){setError(e instanceof Error?e.message:String(e));setPlaying(false)}}
    finally{loadingRef.current=false;if(mounted.current)setLoading(false)}
  }
  function seek(fraction:number){const a=audio.current;if(!ready||!a||!Number.isFinite(a.duration)||a.duration<=0)return;a.currentTime=Math.min(.99,Math.max(0,fraction))*a.duration;refresh()}
  function cycleRate(){const next=RATES[(RATES.indexOf(sharedRate)+1)%RATES.length];sharedRate=next;setRate(next);if(activeAudio)activeAudio.playbackRate=next;if(audio.current)audio.current.playbackRate=next;notifyPlayback()}
  function save(){if(!ownedUrl.current)return;const a=document.createElement('a');a.href=ownedUrl.current;a.download=media.name.replace(/[\\/\x00-\x1f]/g,'_').slice(0,200)||'voice';document.body.appendChild(a);a.click();a.remove()}
  return <section className="nx-voice-card" aria-label="Голосовое сообщение">
    <audio ref={audio} preload="metadata" hidden onLoadedMetadata={refresh} onTimeUpdate={refresh} onPause={()=>setPlaying(false)} onPlay={()=>{if(activeAudio!==audio.current){audio.current?.pause();return}setPlaying(true)}} onEnded={()=>{setPlaying(false);if(audio.current)audio.current.currentTime=0;setElapsed(0);setProgress(0)}} onError={()=>{if(ownedUrl.current){setError('Не удалось воспроизвести это голосовое сообщение');setPlaying(false)}}}/>
    <button className="nx-voice-play" disabled={loading} onClick={()=>void toggle()} aria-label={playing?'Пауза голосового сообщения':'Воспроизвести голосовое сообщение'} title={playing?'Пауза':ready?'Воспроизвести':'Загрузить, проверить и воспроизвести'}>{loading?<span className="nx-voice-spinner" aria-hidden="true"/>:<svg width="20" height="20" viewBox="0 0 24 24" aria-hidden="true" fill="currentColor">{playing?<><rect x="6.5" y="5" width="4" height="14" rx="1"/><rect x="13.5" y="5" width="4" height="14" rx="1"/></>:<path d="M8 5.3c0-1 .9-1.6 1.8-1.1l11 6.7a1.3 1.3 0 0 1 0 2.2l-11 6.7c-.9.5-1.8-.1-1.8-1.1Z"/>}</svg>}</button>
    <div className="nx-voice-body">
      <div className="nx-voice-wave"><div className="nx-voice-bars" aria-hidden="true">{bars.map((bar,i)=><i key={i} style={{height:`${Math.max(3,bar*.24)}px`}} className={progress>0&&i/(bars.length-1)<=progress?'played':''}/>)}</div><input type="range" min="0" max="1000" step="1" value={Math.round(progress*1000)} disabled={!ready} onChange={e=>seek(Number(e.target.value)/1000)} aria-label="Позиция голосового сообщения" aria-valuetext={`${timeLabel(elapsed)} из ${timeLabel(duration)}`}/></div>
      <div className="nx-voice-footer"><span>{ready?`${timeLabel(elapsed)} / ${timeLabel(duration)}`:timeLabel(duration)}</span>{ready&&active&&<button className="nx-voice-rate" aria-label={`Скорость воспроизведения ${String(rate).replace('.',',')}×`} title="Изменить скорость" onClick={cycleRate}>{String(rate).replace('.',',')}×</button>}{ready&&<button className="nx-voice-save" onClick={save} aria-label="Сохранить вложение" title="Сохранить файл"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M12 3v12m-5-5 5 5 5-5M4 17v4h16v-4"/></svg></button>}</div>
    </div>
    {error&&<small role="alert" className="nx-voice-error">{error}</small>}
  </section>
}
