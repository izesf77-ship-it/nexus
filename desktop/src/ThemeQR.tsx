import {useMemo,useState} from 'react';
import {profileMatrix} from './ProfileQR';
export function ThemeQR({link}:{link:string}){
 const matrix=useMemo(()=>{try{return link.length<=2000?profileMatrix(link):null}catch{return null}},[link]);
 const [shown,setShown]=useState(false),[error,setError]=useState('');
 if(!matrix)return <p className="muted">Ссылка слишком длинная для QR. Используйте копирование ссылки.</p>;
 const count=matrix.length+8;
 const path=matrix.flatMap((row,r)=>row.map((dark,c)=>dark?`M${c+4} ${r+4}h1v1h-1z`:'')).join('');
 async function save(){
  const canvas=document.createElement('canvas'),scale=8;canvas.width=canvas.height=count*scale;
  const ctx=canvas.getContext('2d');if(!ctx){setError('Не удалось создать QR');return}
  ctx.fillStyle='#fff';ctx.fillRect(0,0,canvas.width,canvas.height);ctx.fillStyle='#000';matrix!.forEach((row,r)=>row.forEach((v,c)=>{if(v)ctx.fillRect((c+4)*scale,(r+4)*scale,scale,scale)}));
  const blob=await new Promise<Blob|null>(resolve=>canvas.toBlob(resolve,'image/png'));if(!blob){setError('Не удалось создать QR');return}
  const url=URL.createObjectURL(blob),a=document.createElement('a');a.href=url;a.download='Nexus-Theme-QR.png';a.click();setTimeout(()=>URL.revokeObjectURL(url),2000);
 }
 return <><button className="secondary wide" onClick={()=>setShown(!shown)}>{shown?'Скрыть QR темы':'Показать QR темы'}</button>{shown&&<><div className="theme-qr"><svg xmlns="http://www.w3.org/2000/svg" viewBox={`0 0 ${count} ${count}`} role="img" aria-label="QR-код темы Nexus" shapeRendering="crispEdges"><rect width={count} height={count} fill="#fff"/><path d={path} fill="#000"/></svg></div><button className="secondary wide" onClick={()=>void save()}>Сохранить QR темы (PNG)</button>{error&&<p role="alert">{error}</p>}</>}</>
}
