import {useEffect,useRef,useState} from 'react';
import {Icon} from './icons';
import type {NexusClient,User} from './client';
const MAX_PHOTOS=20,MAX_INPUT=16*1024*1024,MAX_TOTAL_INPUT=128*1024*1024,MAX_PIXELS=16_000_000,MAX_BYTES=4*1024*1024;
type Item={key:number;name:string;blob:Blob;url:string};
type Result={done:number;total:number;message:string;uncertain:boolean};

/** Inspect dimensions without decoding huge compressed inputs. JPEG SOF must
 * occur within the first MiB; non-image/suspicious inputs fail closed. */
export function profileImageDimensions(buffer:ArrayBuffer,mime:string):{width:number;height:number}|null{
 const b=new Uint8Array(buffer),d=new DataView(buffer);
 if(mime==='image/png'){
  const sig=[137,80,78,71,13,10,26,10];if(b.length<24||!sig.every((v,i)=>b[i]===v)||d.getUint32(8)!==13||String.fromCharCode(...b.slice(12,16))!=='IHDR')return null;
  return {width:d.getUint32(16),height:d.getUint32(20)};
 }
 if(mime!=='image/jpeg'||b.length<4||b[0]!==0xff||b[1]!==0xd8)return null;
 let i=2;
 while(i+2<b.length){
  if(b[i++]!==0xff)return null;
  while(i<b.length&&b[i]===0xff)i++;
  if(i>=b.length)return null;
  const marker=b[i++];if(marker===0xd9||marker===0xda||marker===0)return null;
  if(marker===0x01||marker>=0xd0&&marker<=0xd7)continue;
  if(i+2>b.length)return null;const length=d.getUint16(i);if(length<2||i+length>b.length)return null;
  if([0xc0,0xc1,0xc2,0xc3,0xc5,0xc6,0xc7,0xc9,0xca,0xcb,0xcd,0xce,0xcf].includes(marker)){
   if(length<8)return null;return {height:d.getUint16(i+3),width:d.getUint16(i+5)};
  }
  i+=length;
 }
 return null;
}
async function prepare(file:File):Promise<Blob>{
 if(!['image/jpeg','image/png'].includes(file.type)||file.size<1||file.size>MAX_INPUT)throw Error('JPEG или PNG до 16 МБ');
 const dims=profileImageDimensions(await file.slice(0,1024*1024).arrayBuffer(),file.type);
 if(!dims||!dims.width||!dims.height||dims.width>16000||dims.height>16000||dims.width*dims.height>MAX_PIXELS)throw Error('Не поддерживаемый размер или формат фото');
 const bitmap=await createImageBitmap(file);
 try{
  if(bitmap.width>16000||bitmap.height>16000||bitmap.width*bitmap.height>MAX_PIXELS||!bitmap.width||!bitmap.height)throw Error('Слишком большое фото');
  const scale=Math.min(1,1600/Math.max(bitmap.width,bitmap.height)),canvas=document.createElement('canvas');
  canvas.width=Math.max(1,Math.round(bitmap.width*scale));canvas.height=Math.max(1,Math.round(bitmap.height*scale));
  const c=canvas.getContext('2d');if(!c)throw Error('Не удалось подготовить фото');c.fillStyle='#FFFFFF';c.fillRect(0,0,canvas.width,canvas.height);c.drawImage(bitmap,0,0,canvas.width,canvas.height);
  const blob=await new Promise<Blob>((resolve,reject)=>canvas.toBlob(b=>b?resolve(b):reject(Error('Не удалось кодировать фото')),'image/jpeg',.86));
  if(blob.type!=='image/jpeg'||!blob.size||blob.size>MAX_BYTES)throw Error('Подготовленное фото превышает 4 МБ');
  return blob;
 }finally{bitmap.close()}
}
export function ProfilePhotoBatch({client,owner,remaining,onCommitted,onRefresh}:{client:NexusClient;owner:string;remaining:number|null;onCommitted:(p:User)=>void;onRefresh:()=>void}){
 const input=useRef<HTMLInputElement>(null),items=useRef<Item[]>([]),generation=useRef(0),account=useRef(owner),running=useRef(false),stop=useRef(false),last=useRef<User|null>(null),serial=useRef(0);
 account.current=owner;
 const [queue,setQueue]=useState<Item[]>([]),[dialog,setDialog]=useState(false),[preparing,setPreparing]=useState(false),[uploading,setUploading]=useState(false),[done,setDone]=useState(0),[error,setError]=useState(''),[result,setResult]=useState<Result|null>(null);
 function release(){for(const x of items.current)URL.revokeObjectURL(x.url);items.current=[]}
 function clear(){generation.current++;stop.current=true;release();setQueue([]);setError('');setResult(null);setDone(0);setPreparing(false)}
 useEffect(()=>{clear();setDialog(false);return()=>{generation.current++;stop.current=true;release()}},[owner]);
 function close(){if(running.current){stop.current=true;return}clear();setDialog(false)}
 async function choose(files:File[]){
  if(!files.length||running.current)return;
  clear();setDialog(true);
  if(remaining===null||files.length>Math.min(MAX_PHOTOS,remaining)){setError('Свободно мест: '+(remaining??0)+'. Выберите не больше.');return}
  if(files.reduce((n,f)=>n+f.size,0)>MAX_TOTAL_INPUT){setError('Общий размер исходных файлов превышает 128 МБ');return}
  const n=++generation.current,myOwner=owner;stop.current=false;setPreparing(true);
  try{
   for(const file of files){
    let blob:Blob;
    try{blob=await prepare(file)}catch(e){throw Error(file.name+': '+String(e instanceof Error?e.message:e))}
    if(n!==generation.current||account.current!==myOwner)return;
    const x={key:++serial.current,name:file.name,blob,url:URL.createObjectURL(blob)};
    items.current=[...items.current,x];setQueue([...items.current]);
   }
  }catch(e){if(n===generation.current){release();setQueue([]);setError(String(e instanceof Error?e.message:e))}}finally{if(n===generation.current)setPreparing(false)}
 }
 function remove(key:number){if(running.current||preparing)return;const x=items.current.find(i=>i.key===key);if(x)URL.revokeObjectURL(x.url);items.current=items.current.filter(i=>i.key!==key);setQueue([...items.current])}
 function move(i:number,step:number){if(running.current||preparing||i+step<0||i+step>=items.current.length)return;const list=[...items.current];[list[i],list[i+step]]=[list[i+step],list[i]];items.current=list;setQueue(list)}
 async function upload(){
  if(!client.addProfilePhoto||!client.listProfilePhotos||running.current||preparing||result||!items.current.length)return;
  const n=generation.current,myOwner=owner,list=[...items.current];let completed=0,ambiguous=false;let message='';
  running.current=true;stop.current=false;last.current=null;setUploading(true);setError('');
  const active=()=>n===generation.current&&account.current===myOwner&&!stop.current;
  try{
   const fresh=await client.listProfilePhotos(myOwner);
   if(!Array.isArray(fresh)||fresh.length>MAX_PHOTOS||list.length>MAX_PHOTOS-fresh.length)throw Error('Количество свободных мест изменилось. Обновите галерею.');
   for(const item of list){
    if(!active())break;
    const bytes=new Uint8Array(await item.blob.arrayBuffer());
    if(!active()){bytes.fill(0);break}
    try{
     ambiguous=true;
     const p=await client.addProfilePhoto({owner:myOwner,confirmed:true,mime:'image/jpeg',bytes});
     if(p?.id!==myOwner)throw Error('Профиль изменился');
     ambiguous=false;completed++;last.current=p;
     if(n===generation.current)setDone(completed)
    }finally{bytes.fill(0)}
   }
   message=completed===list.length?'Все фотографии добавлены.':'Остановлено. Подтверждённые фото остаются в профиле.';
  }catch(e){message=String(e instanceof Error?e.message:e)+(ambiguous?' Результат последней загрузки не подтверждён: проверьте галерею, не повторяйте её автоматически.':'')}
  finally{
   // A lost reply can still mean the server committed the photo. Re-read
   // the authenticated profile, but never retry the uncertain upload.
   let confirmed=last.current;
   if(n===generation.current&&account.current===myOwner&&client.getProfile){
    try{const p=await client.getProfile();if(p?.id===myOwner)confirmed=p}catch{/* retain last confirmed profile only */}
   }
   running.current=false;
   if(n===generation.current&&account.current===myOwner){
    setUploading(false);setResult({done:completed,total:list.length,message,uncertain:ambiguous});
    if(confirmed)onCommitted(confirmed);onRefresh();
   }
   last.current=null;
  }
 }
 return <><input ref={input} hidden type="file" multiple accept="image/jpeg,image/png" aria-label="Выбрать фотографии профиля" onChange={e=>{const files=Array.from(e.target.files??[]);e.target.value='';void choose(files)}}/><button className="secondary" disabled={remaining===null||remaining<=0||uploading} onClick={()=>input.current?.click()}><Icon name="plus" size={18}/> Добавить фото</button>{dialog&&<div className="modal-backdrop"><section className="modal-card profile-photo-batch" role="dialog" aria-modal="true" aria-label="Добавить фотографии профиля"><div className="modal-head"><h2>Добавить фото профиля</h2><button className="icon-btn" disabled={uploading} aria-label="Закрыть выбор фото" onClick={close}><Icon name="close"/></button></div><p className="muted">До 20 фото в профиле. Это публичные изображения, не E2EE. Загружаются по порядку; последнее добавленное становится основным.</p>{preparing&&<p role="status">Подготавливаем фотографии…</p>}{error&&<p role="alert" className="alert">{error}</p>}<div className="profile-batch-grid">{queue.map((x,i)=><article key={x.key} className="profile-batch-item"><img src={x.url} alt={'Предпросмотр фото '+(i+1)}/><span className="muted">{i+1}. {x.name}</span>{!uploading&&!result&&!preparing&&<div><button className="icon-btn" aria-label={'Переместить фото '+(i+1)+' раньше'} disabled={i===0} onClick={()=>move(i,-1)}>↑</button><button className="icon-btn" aria-label={'Переместить фото '+(i+1)+' позже'} disabled={i===queue.length-1} onClick={()=>move(i,1)}>↓</button><button className="icon-btn" aria-label={'Убрать фото '+(i+1)} onClick={()=>remove(x.key)}><Icon name="close" size={16}/></button></div>}{(uploading||result)&&i<done&&<span className="muted">Добавлено</span>}</article>)}</div>{uploading&&<p role="status">Загружено {done} из {queue.length}</p>}{result&&<div role={result.uncertain?'alert':'status'}><p>{result.message}</p><p>Подтверждено: {result.done} из {result.total}.</p></div>}<div className="form-actions">{uploading?<button className="secondary" onClick={()=>{stop.current=true;setError('Остановка после текущей загрузки…')}}>Остановить после текущей</button>:<button className="secondary" onClick={close}>{result?'Готово':'Отмена'}</button>}{!uploading&&!result&&<button className="primary" disabled={!queue.length||preparing||!!error||remaining===null||queue.length>remaining} onClick={()=>void upload()}>Подтвердить загрузку ({queue.length})</button>}</div></section></div>}</>
}
