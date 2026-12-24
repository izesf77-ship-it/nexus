import {useEffect,useRef,useState} from 'react';
import {Icon} from './icons';
import type {Chat,NexusClient,User} from './client';

export function ChatListActions({chat,client,demo,onUpdated,onDeleted,onProfile}:{chat:Chat;client?:NexusClient|null;demo:boolean;onUpdated:(chat:Chat)=>void;onDeleted:(id:string)=>void;onProfile:(user:User)=>void}){
 const active=useRef(false);useEffect(()=>{active.current=true;return()=>{active.current=false}},[]);
 const [mode,setMode]=useState<'none'|'rename'|'delete'>('none'),[title,setTitle]=useState(chat.title),[busy,setBusy]=useState(false),[error,setError]=useState('');
 const canRename=chat.kind==='group'&&(demo||!!client?.renameChat&&['owner','admin'].includes(chat.myRole||''));
 const canDelete=chat.kind==='direct'&&(demo||!!client?.deleteDirectChat);
 async function perform(action:'read'|'rename'|'delete'){
  if(busy)return;setBusy(true);setError('');try{
   if(action==='delete'){
    if(!canDelete||mode!=='delete')throw Error('Требуется подтверждение удаления');
    if(!demo&&await client!.deleteDirectChat!(chat.id,{confirmed:true})!==true)throw Error('Удаление не подтверждено');
    if(active.current)onDeleted(chat.id);
   }else{
    if(action==='rename'&&(!canRename||mode!=='rename'||!title.trim()))throw Error('Введите название');
    if(action==='read'&&!(demo||client?.markChatRead))throw Error('Функция не поддерживается');
    const changed=demo?{...chat,...(action==='read'?{unread:0}:{title:title.trim()})}:action==='read'?await client!.markChatRead!(chat.id):await client!.renameChat!(chat.id,title.trim());
    if(!changed||changed.id!==chat.id)throw Error('Сервер подтвердил другой чат');
    if(active.current){onUpdated(changed);setMode('none');if(action==='read'&&changed.unread>0)setError('Сервер ещё сообщает о новых непрочитанных сообщениях.');}
   }
  }catch(e){if(active.current)setError(e instanceof Error?e.message:'Действие не выполнено.')}
  finally{if(active.current)setBusy(false)}
 }
 return <div className="chat-list-more-actions">
  {chat.kind==='direct'&&chat.peer&&<><button className="secondary wide" disabled={busy} onClick={()=>onProfile(chat.peer!)}><Icon name="user" size={18}/> Профиль</button>{chat.peer.username&&<button className="secondary wide" disabled={busy} onClick={()=>void navigator.clipboard.writeText('@'+chat.peer!.username).catch(()=>setError('Буфер обмена недоступен'))}><Icon name="copy" size={18}/> Скопировать @{chat.peer.username}</button>}</>}

  {chat.unread>0&&(demo||client?.markChatRead)&&<button className="secondary wide" disabled={busy} onClick={()=>void perform('read')}><Icon name="check" size={18}/> Отметить прочитанным</button>}
  {canRename&&mode!=='rename'&&<button className="secondary wide" disabled={busy} onClick={()=>{setMode('rename');setTitle(chat.title);setError('')}}><Icon name="edit" size={18}/> Переименовать группу</button>}
  {canDelete&&mode!=='delete'&&<button className="secondary wide destructive-menu" disabled={busy} onClick={()=>{setMode('delete');setError('')}}><Icon name="trash" size={18}/> Удалить чат</button>}
  {mode==='rename'&&<div className="chat-action-confirm"><label htmlFor="rename-chat-title">Новое название группы</label><input id="rename-chat-title" maxLength={64} value={title} onChange={e=>setTitle(e.target.value)} disabled={busy}/><div className="form-actions"><button className="secondary" disabled={busy} onClick={()=>setMode('none')}>Отмена</button><button className="primary" disabled={busy||!title.trim()} onClick={()=>void perform('rename')}>Сохранить</button></div></div>}
  {mode==='delete'&&<div className="chat-action-confirm"><b>Удалить «{chat.title}»?</b><p className="muted">{demo?'Чат исчезнет только из локального демо.':'Чат исчезнет из списка, локальная история и черновик этого диалога будут удалены. Эта операция не удаляет копии сообщений у собеседника.'}</p><div className="form-actions"><button className="secondary" disabled={busy} onClick={()=>setMode('none')}>Отмена</button><button className="primary danger" disabled={busy} onClick={()=>void perform('delete')}>Подтвердить удаление</button></div></div>}
  {error&&<p role="alert" className="alert">{error}</p>}
 </div>
}
