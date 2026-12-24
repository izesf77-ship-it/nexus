import {useEffect,useMemo,useRef,useState} from 'react';
import qrcode from 'qrcode-generator';
import {Icon,VerifiedBadge} from './icons';
import './ProfileQR.css';

const PROFILE_HOST='https://nexus.valhalla.zoomix-one.ru';
export function profileLink(username:string):string|null {
  // Match server-accepted profile names; no arbitrary URL or query injection.
  const clean=username.trim().toLowerCase();
  return /^[a-z][a-z0-9_]{3,31}$/.test(clean)?PROFILE_HOST+'/u/'+clean:null;
}
export function profileMatrix(link:string):boolean[][] {
  const qr=qrcode(0,'M');
  qr.addData(link,'Byte');
  qr.make();
  const n=qr.getModuleCount();
  return Array.from({length:n},(_,r)=>Array.from({length:n},(_,c)=>qr.isDark(r,c)));
}
const quiet=4;
function QRIcon(){return <svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><rect x="3" y="3" width="7" height="7" rx="1.5"/><rect x="14" y="3" width="7" height="7" rx="1.5"/><rect x="3" y="14" width="7" height="7" rx="1.5"/><path d="M6.5 6.5h.01m11 0h.01m-11 11h.01M14 14h3v3h4v4h-4m-3 0v-3m7-4h.01"/></svg>}
export function ProfileQR({username,name,verified=false}:{username:string;name:string;verified?:boolean}) {
  const link=profileLink(username);
  const matrix=useMemo(()=>link?profileMatrix(link):null,[link]);
  const [open,setOpen]=useState(false),[notice,setNotice]=useState('');
  const trigger=useRef<HTMLButtonElement>(null),modal=useRef<HTMLDialogElement>(null);
  useEffect(()=>{
    if(!open)return;
    const d=modal.current;
    if(d&&!d.open)d.showModal();
    return()=>{if(d?.open)d.close()};
  },[open]);
  function close(){setOpen(false);setNotice('');trigger.current?.focus()}
  if(!link||!matrix)return null;
  const count=matrix.length+quiet*2;
  const path=matrix.flatMap((row,r)=>row.map((dark,c)=>dark?`M${c+quiet} ${r+quiet}h1v1h-1z`:'')).join('');
  async function copy(){try{await navigator.clipboard.writeText(link!);setNotice('Ссылка скопирована')}catch{setNotice('Буфер обмена недоступен. Выделите ссылку вручную.')}}
  async function download(){
    const canvas=document.createElement('canvas'),scale=12;
    canvas.width=canvas.height=count*scale;
    const ctx=canvas.getContext('2d');
    if(!ctx){setNotice('Не удалось сохранить QR-код');return}
    ctx.fillStyle='#fff';ctx.fillRect(0,0,canvas.width,canvas.height);
    ctx.fillStyle='#000';matrix!.forEach((row,r)=>row.forEach((dark,c)=>{if(dark)ctx.fillRect((c+quiet)*scale,(r+quiet)*scale,scale,scale)}));
    const blob=await new Promise<Blob|null>(resolve=>canvas.toBlob(resolve,'image/png'));
    if(!blob){setNotice('Не удалось сохранить QR-код');return}
    const url=URL.createObjectURL(blob),a=document.createElement('a');
    a.href=url;a.download='Nexus-'+username.toLowerCase()+'-QR.png';a.click();
    setTimeout(()=>URL.revokeObjectURL(url),2000);
    setNotice('QR-код подготовлен к сохранению');
  }
  return <><button ref={trigger} className="profile-qr-trigger" onClick={()=>setOpen(true)} aria-label="QR-код профиля" title="Поделиться профилем"><QRIcon/></button>
  {open&&<dialog ref={modal} className="profile-qr-dialog" aria-label="QR-код профиля" onCancel={e=>{e.preventDefault();close()}} onClick={e=>{if(e.target===modal.current)close()}}>
    <div className="profile-qr-inner">
      <header><h2>QR-код профиля</h2><button className="icon-btn" onClick={close} aria-label="Закрыть QR-код"><Icon name="close"/></button></header>
      <div className="profile-qr-name"><strong>{name}</strong><VerifiedBadge value={verified}/></div>
      <span className="profile-qr-handle">@{username}</span>
      <div className="profile-qr-card"><svg xmlns="http://www.w3.org/2000/svg" viewBox={`0 0 ${count} ${count}`} role="img" aria-label="Сканируемый QR-код ссылки Nexus" shapeRendering="crispEdges"><rect width={count} height={count} fill="#fff"/><path d={path} fill="#000"/></svg></div>
      <p className="muted profile-qr-copy">Наведите камеру телефона, чтобы открыть публичный профиль в Nexus.</p>
      <div className="profile-qr-link"><input readOnly aria-label="Публичная ссылка профиля" value={link} onFocus={e=>e.target.select()}/><button className="icon-btn" onClick={()=>void copy()} aria-label="Скопировать ссылку"><Icon name="copy" size={18}/></button></div>
      <div className="profile-qr-actions"><button className="secondary" onClick={()=>void copy()}><Icon name="copy" size={18}/> Копировать</button><button className="primary" onClick={()=>void download()}><Icon name="download" size={18}/> Сохранить QR</button></div>
      <span role="status" className="muted profile-qr-notice">{notice}</span>
    </div>
  </dialog>}</>
}
