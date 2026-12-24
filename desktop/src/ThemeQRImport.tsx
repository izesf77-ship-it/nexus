import {useEffect,useRef,useState} from 'react';
import {themeFromLink} from './themes';
// Refuse unreasonable compressed image dimensions before invoking the decoder.
const MAX_FILE=12*1024*1024,MAX_SIDE=4096,MAX_PIXELS=16*1024*1024;
function dimensions(data:Uint8Array,mime:string){
 const v=new DataView(data.buffer,data.byteOffset,data.byteLength);
 if(mime==='image/png'&&data.length>=33&&data[0]===137&&data[1]===80&&data[2]===78&&data[3]===71&&data[4]===13&&data[5]===10&&data[6]===26&&data[7]===10&&v.getUint32(8)===13&&v.getUint32(12)===0x49484452)return [v.getUint32(16),v.getUint32(20)];
 if(mime!=='image/jpeg'||data.length<4||data[0]!==255||data[1]!==216)return null;
 let i=2;
 while(i+4<=data.length){
  if(data[i++]!==255)return null;while(data[i]===255)i++;const marker=data[i++];
  if(marker===0xda||marker===0xd9||marker===0||i+2>data.length)return null;
  const len=v.getUint16(i);if(len<2||i+len>data.length)return null;
  if([0xc0,0xc1,0xc2].includes(marker)&&len>=8)return [v.getUint16(i+5),v.getUint16(i+3)];
  i+=len;
 }
 return null
}
export async function decodeThemeQR(file:File):Promise<string>{
 if(!['image/png','image/jpeg'].includes(file.type)||file.size<=0||file.size>MAX_FILE)throw Error('Выберите PNG или JPEG размером до 12 МБ.');
 const size=dimensions(new Uint8Array(await file.arrayBuffer()),file.type);
 if(!size||!size.every(v=>Number.isSafeInteger(v)&&v>0&&v<=MAX_SIDE)||size[0]*size[1]>MAX_PIXELS)throw Error('Неверное или слишком большое изображение.');
 const bitmap=await createImageBitmap(file);
 try{
  if(bitmap.width!==size[0]||bitmap.height!==size[1])throw Error('Размер изображения изменился при декодировании.');
  const ratio=Math.min(1,1800/Math.max(bitmap.width,bitmap.height)),canvas=document.createElement('canvas');
  canvas.width=Math.max(1,Math.round(bitmap.width*ratio));canvas.height=Math.max(1,Math.round(bitmap.height*ratio));
  const ctx=canvas.getContext('2d',{willReadFrequently:true});if(!ctx)throw Error('Графический декодер недоступен.');
  ctx.fillStyle='#fff';ctx.fillRect(0,0,canvas.width,canvas.height);ctx.drawImage(bitmap,0,0,canvas.width,canvas.height);
  const {default:jsQR}=await import('jsqr'),result=jsQR(ctx.getImageData(0,0,canvas.width,canvas.height).data,canvas.width,canvas.height,{inversionAttempts:'attemptBoth'});
  if(!result||!result.data.startsWith('nexus://theme/'))throw Error('На фото не найден QR-код темы Nexus.');
  themeFromLink(result.data);return result.data;
 }finally{bitmap.close()}
}
export function ThemeQRImport({onDecoded}:{onDecoded:(link:string)=>void}){
 const [busy,setBusy]=useState(false),[error,setError]=useState('');
 const alive=useRef(true);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false}},[]);
 async function read(file?:File){if(!file||busy)return;setBusy(true);setError('');try{const link=await decodeThemeQR(file);if(alive.current)onDecoded(link)}catch(e){if(alive.current)setError(e instanceof Error?e.message:'Не удалось распознать QR-код')}finally{if(alive.current)setBusy(false)}}
 return <div className="settings-card"><h3>Импорт QR с фотографии</h3><p className="muted">Выберите снимок QR-кода. Распознавание выполняется на устройстве, без камеры, сети и загрузки файла. Тема не применяется автоматически.</p><label className="secondary">{busy?'Распознавание…':'Выбрать снимок QR'}<input type="file" aria-label="Фото QR-кода темы" accept="image/png,image/jpeg" disabled={busy} onChange={e=>{void read(e.target.files?.[0]);e.target.value=''}}/></label>{error&&<p role="alert" className="alert">{error}</p>}</div>
}
