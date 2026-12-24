import {useEffect,useRef,useState} from 'react';
import type {MediaDraft} from './Media';
import {MAX_ATTACHMENT,makeDraft,sizeLabel} from './Media';
import {Icon} from './icons';
import './batch-attachment-review.css';

// Browser memory is bounded independently of individual encrypted upload limits.
export const MAX_BATCH_COUNT=10;
export const MAX_BATCH_BYTES=96*1024*1024;
export type BatchFile={id:string;draft:MediaDraft};
export type AttachmentBatch={id:string;chatId:string;recipient:string;ownerId:string;files:BatchFile[];caption:string;initialDraft:string;replyTo?:string;sent:number;captionCommitted:boolean;locked:boolean;uncertain?:{id:string;name:string;detail:string};error?:string};

export async function makeBatchFiles(files:File[]):Promise<BatchFile[]>{
 if(!files.length)return [];
 if(files.length>MAX_BATCH_COUNT)throw Error(`Можно выбрать не более ${MAX_BATCH_COUNT} файлов за раз.`);
 if(files.some(f=>f.size<1||f.size>MAX_ATTACHMENT))throw Error('Каждый файл должен быть от 1 байта до 32 МБ.');
 if(files.reduce((sum,f)=>sum+f.size,0)>MAX_BATCH_BYTES)throw Error('Общий размер выбранных файлов не должен превышать 96 МБ.');
 const result:BatchFile[]=[];
 try{for(const file of files)result.push({id:crypto.randomUUID(),draft:await makeDraft(file)});return result}catch(e){wipeBatchFiles(result);throw e}
}
export function wipeBatchFiles(files:BatchFile[]){for(const item of files)item.draft.bytes.fill(0)}

// Only local raster and known video formats are rendered. Documents, SVG and
// HTML are not navigated or embedded; no remote image requests are possible.
const previewImages=new Set(['image/png','image/jpeg','image/webp','image/gif']);
const previewVideos=new Set(['video/mp4','video/webm','video/quicktime']);
function FilePreview({file}:{file:MediaDraft}){
 const [url,setUrl]=useState(''),[failed,setFailed]=useState(false);
 const image=previewImages.has(file.mime),video=previewVideos.has(file.mime);
 useEffect(()=>{setFailed(false);if(!image&&!video)return;const local=URL.createObjectURL(new Blob([Uint8Array.from(file.bytes)],{type:file.mime}));setUrl(local);return()=>URL.revokeObjectURL(local)},[file,image,video]);
 return <div className="batch-thumbnail">{url&&!failed&&image?<img src={url} alt="Локальный предпросмотр" onError={()=>setFailed(true)}/>:url&&!failed&&video?<video src={url} preload="metadata" muted playsInline onError={()=>setFailed(true)}/>:<Icon name={file.kind==='photo'?'image':file.kind==='video'?'video':file.kind==='audio'?'volume':'paperclip'} size={31}/>}</div>
}

type ReviewProps={batch:AttachmentBatch;busy:boolean;recipientAvailable:boolean;onCaption:(caption:string)=>void;onRemove:(id:string)=>void;onMove:(id:string,delta:-1|1)=>void;onExcludeUncertain:()=>void;onReturn:()=>void;onCancel:()=>void;onSend:()=>void};
export function BatchAttachmentReview({batch,busy,recipientAvailable,onCaption,onRemove,onMove,onExcludeUncertain,onReturn,onCancel,onSend}:ReviewProps){
 const dialog=useRef<HTMLElement|null>(null),[confirmDiscard,setConfirmDiscard]=useState(false);
 useEffect(()=>{const before=document.activeElement instanceof HTMLElement?document.activeElement:null;dialog.current?.focus();return()=>{if(before?.isConnected)before.focus()}},[]);
 const requestCancel=()=>{if(busy)return;if(batch.locked||batch.uncertain||batch.sent)setConfirmDiscard(true);else onCancel()};
 const hasError=Boolean(batch.uncertain||batch.error),multi=batch.files.length+batch.sent>1;
 const count=batch.files.length;
 const title=batch.sent?`Осталось ${count}`:multi?`Вложения · ${count}`:'Вложение';
 const message=busy?'Шифрование и отправка…':count===1?'Отправить вложение':`Отправить ${count} ${count>=2&&count<=4?'файла':'файлов'}`;
 return <div className="modal-backdrop" onClick={()=>!batch.locked&&!batch.uncertain&&requestCancel()}><section ref={dialog} tabIndex={-1} onKeyDown={e=>{if(e.key==='Escape'){e.preventDefault();e.stopPropagation();requestCancel();return}if(e.key!=='Tab')return;const nodes=Array.from(dialog.current?.querySelectorAll<HTMLElement>('button:not([disabled]),textarea:not([disabled]),[tabindex="0"]')||[]).filter(n=>n.getClientRects().length);const first=nodes[0],last=nodes[nodes.length-1];if(!first||!last){e.preventDefault();return}if(e.shiftKey&&(document.activeElement===first||document.activeElement===dialog.current)){e.preventDefault();last.focus()}else if(!e.shiftKey&&(document.activeElement===last||document.activeElement===dialog.current)){e.preventDefault();first.focus()}}} role="dialog" aria-modal="true" aria-label="Отправить вложение" className="modal-card batch-review" onClick={e=>e.stopPropagation()}>
 <div className="batch-head"><div className="batch-title-icon"><Icon name="paperclip" size={24}/></div><div><h2>{title}</h2><p>Получатель: <b>{batch.recipient}</b></p></div><button className="icon-btn" disabled={busy} aria-label="Отмена вложения" onClick={requestCancel}><Icon name="close"/></button></div>
 <div className="batch-status"><Icon name="shield" size={17}/><span>Файлы остаются только на устройстве до подтверждения. Отправка по очереди через MLS.</span></div>
 {batch.sent>0&&<div className="batch-progress" role="status"><Icon name="check" size={18}/><span>Подтверждено сервером: {batch.sent}. Повторной отправки этих файлов не будет.</span></div>}
 <div className="batch-files" aria-label="Выбранные вложения">{batch.files.map((item,index)=><article className={'batch-file'+(batch.uncertain?.id===item.id?' uncertain':'')} key={item.id}><FilePreview file={item.draft}/><div className="batch-file-content"><div className="batch-file-index">{index+1+batch.sent}. {item.draft.kind==='photo'?'Фото':item.draft.kind==='video'?'Видео':item.draft.kind==='audio'?'Аудио':'Документ'}</div><b title={item.draft.name}>{item.draft.name}</b><span>{sizeLabel(item.draft.bytes.byteLength)}</span>{batch.uncertain?.id===item.id&&<small>Статус передачи неизвестен</small>}</div><div className="batch-file-actions">{multi&&<><button className="icon-btn" aria-label={`Выше ${item.draft.name}`} disabled={busy||batch.locked||index===0} onClick={()=>onMove(item.id,-1)}><Icon name="up" size={16}/></button><button className="icon-btn" aria-label={`Ниже ${item.draft.name}`} disabled={busy||batch.locked||index===count-1} onClick={()=>onMove(item.id,1)}><Icon name="up" size={16} style={{transform:'rotate(180deg)'}}/></button></>}<button className="icon-btn remove-batch-file" aria-label={`Убрать ${item.draft.name}`} disabled={busy||batch.uncertain?.id===item.id} onClick={()=>onRemove(item.id)}><Icon name="trash" size={17}/></button></div></article>)}</div>
 {batch.uncertain&&<div className="batch-failure" role="alert"><b>Не удалось подтвердить «{batch.uncertain.name}».</b><p>{batch.uncertain.detail}</p><p>Проверьте чат. Чтобы не создать дубликат, этот файл не отправляется повторно автоматически. Остальные файлы сохранены в очереди.</p><button className="secondary" disabled={busy} onClick={onExcludeUncertain}>Не повторять этот файл</button></div>}
 {batch.error&&!batch.uncertain&&<p role="alert" className="alert">{batch.error}</p>}
 {!recipientAvailable&&<div className="batch-failure" role="alert"><p>Откройте исходный чат перед продолжением. Его получатель не меняется.</p><button className="secondary" disabled={busy} onClick={onReturn}>Вернуться в исходный чат</button></div>}
 <label className="batch-caption-label">Подпись {multi?'к первому файлу':''}<textarea className="form-textarea" placeholder="Подпись (необязательно)" aria-label="Подпись к вложению" maxLength={4000} value={batch.caption} disabled={busy||batch.locked||batch.captionCommitted} onChange={e=>onCaption(e.target.value)}/></label>
 {multi&&<small className="batch-caption-hint">Подпись и ответ передаются только с первым файлом. Каждый следующий отправляется отдельным сообщением.</small>}
 <div className="batch-footer"><span>{sizeLabel(batch.files.reduce((sum,x)=>sum+x.draft.bytes.byteLength,0))} · {count} шт.</span><button className="primary wide" disabled={busy||!count||!recipientAvailable||Boolean(batch.uncertain)} onClick={onSend}>{message}<Icon name="send" size={18}/></button></div>
 {hasError&&<small className="batch-caption-hint">Закрытие окна отменит только оставшуюся очередь, а подтверждённые сообщения останутся у получателя.</small>}
 {confirmDiscard&&<div className="batch-failure" role="alert"><b>Отменить оставшиеся вложения?</b><p>Оставшиеся файлы больше не будут отправляться. Уже подтверждённые сообщения не удалятся.</p><div className="batch-cancel-actions"><button className="secondary" onClick={()=>setConfirmDiscard(false)}>Продолжить работу</button><button className="secondary batch-discard" onClick={onCancel}>Отменить очередь</button></div></div>}
 </section></div>
}
