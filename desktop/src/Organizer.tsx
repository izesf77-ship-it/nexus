import {useEffect,useRef,useState} from 'react';
import {desktopClient as api,type Chat,type Message} from './client';
import {Icon} from './icons';
import './organizer.css';

type Folder={id:string,name:string,chats:string[]};
type Item={id:string,kind:'note'|'task'|'send'|'reminder',text:string,chat?:string,reply?:string,tag?:string,at?:number,done?:boolean,delay?:boolean,claimed?:boolean};
type Book={folders:Folder[],items:Item[],delay:boolean};
type Page='folders'|'notes'|'later';
type Change=(b:Book)=>void;
const empty=():Book=>({folders:[],items:[],delay:false});
const dateLabel=(ms:number)=>new Date(ms).toLocaleString('ru-RU',{day:'numeric',month:'short',hour:'2-digit',minute:'2-digit'});
const local=(ms:number)=>new Date(ms-new Date(ms).getTimezoneOffset()*60000).toISOString().slice(0,16);
const uid=()=>crypto.randomUUID();

export function useOrganizer(owner:string|undefined,chats:Chat[],ready:boolean,delivered:(m:Message)=>void,saveDraft:()=>Promise<void>,reloadDraft:()=>Promise<void>){
 const [syncStatus,setSyncStatus]=useState('');
 const [current,setCurrent]=useState<{owner:string,book:Book}>();
 const [error,setError]=useState(''),[page,setPage]=useState<Page>(),[filter,select]=useState('');
 const [folder,setFolder]=useState<Folder>(),[item,setItem]=useState<Item>(),[query,setQuery]=useState('');
 const [notice,setNotice]=useState<Item>(),[busy,setBusy]=useState(false);
 const state=useRef<{owner:string,book:Book,busy:boolean}|null>(null);
 const after=useRef<(()=>void)|undefined>(undefined);
 const completed=useRef(delivered);completed.current=delivered;
 const book=owner&&current?.owner===owner?current.book:undefined;
 const selected=book?.folders.find(f=>f.id===filter);
 function close(){setSyncStatus('');setFolder(undefined);setItem(undefined);setPage(undefined);after.current=undefined}
 useEffect(()=>{
   state.current=null;setCurrent(undefined);setError('');setBusy(false);select('');setQuery('');close();setNotice(undefined);
   if(!owner||!api?.getOrganizer||!api.saveOrganizer||!api.sendScheduled)return;
   let live=true;
   void api.getOrganizer(owner).then(raw=>{
     if(!live)return;
     const data:Book=raw?JSON.parse(raw):empty();
     if(!Array.isArray(data.folders)||!Array.isArray(data.items))throw Error();
     state.current={owner,book:data,busy:false};setCurrent({owner,book:data});
   }).catch(()=>{if(live)setError('Не удалось открыть личные данные. Запись отключена.')});
   return ()=>{live=false;state.current=null};
 },[owner]);
 async function edit(change:Change){
   const s=state.current;
   if(!s||s.owner!==owner||s.busy||!api?.saveOrganizer)return false;
   s.busy=true;setBusy(true);
   try{
     const next=structuredClone(s.book);change(next);
     if(!await api.saveOrganizer(s.owner,JSON.stringify(next))||state.current!==s)return false;
     s.book=next;setCurrent({owner:s.owner,book:next});setError('');return true;
   }catch{if(state.current===s)setError('Не удалось сохранить. Проверьте свободное место.');return false}
   finally{s.busy=false;if(state.current===s)setBusy(false)}
 }
 async function sync(){
  const s=state.current;
  if(!s||s.owner!==owner||s.busy||!api?.syncOrganizer)return;
  s.busy=true;setBusy(true);setSyncStatus('Синхронизация…');
  try{
   await saveDraft();
   if(state.current!==s)return;
   const raw=await api.syncOrganizer(owner);
   if(state.current!==s)return;
   s.book=JSON.parse(raw);setCurrent({owner,book:s.book});setError('');
   await reloadDraft();
   if(state.current===s)setSyncStatus('Синхронизировано. Разные версии черновиков сохраняются в заметках.');
  }catch{if(state.current===s)setSyncStatus('Не удалось синхронизировать. Проверьте подключение и поддержку сервером.')}
  finally{s.busy=false;if(state.current===s)setBusy(false)}
 }
 async function remove(id:string,undo=false){
   const current=state.current?.book.items.find(i=>i.id===id);
   if(!current||(undo&&current.claimed))return false;
   return edit(b=>{b.items=b.items.filter(i=>i.id!==id)})
 }
 useEffect(()=>{
   if(!book||!owner||busy||error)return;
   const pending=book.items.filter(i=>i.at&&!i.done&&!i.claimed&&(
     i.kind==='reminder'?!notice:i.kind==='send'&&ready&&chats.some(c=>c.id===i.chat&&c.canSend)
   )).sort((a,b)=>a.at!-b.at!)[0];
   if(!pending)return;
   // A bounded wake-up is not the deadline. Re-check wall time after
   // sleep and clock changes and before claiming a queued message.
   const deadline=pending.at!;
   let handle:ReturnType<typeof setTimeout>;
   function arm(){handle=setTimeout(wake,Math.max(0,Math.min(deadline-Date.now(),60000)))}
   const wake=async()=>{
     const s=state.current;
     if(!s||s.book!==book||s.busy)return;
     if(Date.now()<deadline){arm();return}
     if(pending.kind==='reminder'){setNotice(pending);return}
     if(!pending.chat||!api?.sendScheduled)return;
     // Persist the claim before calling MLS. A crash or ambiguous response
     // leaves a recoverable copy but never causes an automatic duplicate.
     if(!await edit(b=>{b.items.find(i=>i.id===pending.id)!.claimed=true})||s!==state.current)return;
     try{
       const sent=await api.sendScheduled(owner,pending.chat,pending.text,pending.reply);
       if(s!==state.current||sent.chatId!==pending.chat||sent.status!=='sent')return;
       completed.current(sent);await remove(pending.id);
     }catch{/* claimed entry stays visible for manual verification */}
   };
   arm();
   return ()=>clearTimeout(handle);
 },[book,busy,ready,owner,notice,error,chats]);
 function compose(kind:Item['kind'],text:string,chat?:string,reply?:string,onSave?:()=>void){
   setItem({id:uid(),kind,text,chat,reply,at:kind==='note'?undefined:Date.now()+3600000});
   after.current=onSave;
 }
 async function delay(chat:string,text:string,reply?:string){
   if(!book?.delay)return false;
   if(new TextEncoder().encode(text).length>16000){setError('Текст слишком длинный');return false}
   return edit(b=>b.items.unshift({id:uid(),chat,reply,text,kind:'send',delay:true,at:Date.now()+5000}));
 }
 function undo(chat:string,restore:(text:string)=>void){
   const last=book?.items.find(i=>i.delay&&i.chat===chat&&!i.claimed);
   return last&&<div className="nx-undo"><span>{last.text}</span><button disabled={busy} onClick={async()=>{if(await remove(last.id,true))restore(last.text)}}>Отменить</button></div>
 }
 const tabs:Record<Page,string>={folders:'Папки',notes:'Заметки',later:'Позже'};
 const clean=folder?.name.trim()||'';
 const visible=book?.items.filter(i=>page==='notes'?(!i.at&&[i.text,i.tag].join(' ').toLowerCase().includes(query.trim().toLowerCase())):!!i.at)
   .sort((a,b)=>(a.at||0)-(b.at||0))||[];
 const bar=book&&<div className="nx-folders">
  <button onClick={()=>setPage('folders')}><Icon name="bookmark" size={16}/>Папки и заметки</button>
  {!!book.folders.length&&<button aria-pressed={!selected} onClick={()=>select('')}>Все</button>}
  {book.folders.map(f=><button key={f.id} aria-pressed={selected===f} onClick={()=>select(f.id)}>{f.name}</button>)}
 </div>;
 const modal=book&&(page||folder||item)&&<div className="modal-backdrop" onClick={()=>{if(!busy)close()}}>
  <section className="modal-card nx-book" role="dialog" aria-modal="true" aria-label="Мои дела" onClick={e=>e.stopPropagation()} onKeyDown={e=>{if(e.key==='Escape'&&!busy)close()}}>
   <div className="modal-head"><h2>{folder?'Папка':item?item.kind==='send'?'Отправить позже':item.kind==='reminder'?'Напомнить':'Моя заметка':'Мои дела'}</h2><button className="icon-btn" aria-label="Закрыть" disabled={busy} onClick={close}><Icon name="close"/></button></div>
   {error&&<p role="alert">{error}</p>}
   {folder?<><input autoFocus aria-label="Название папки" placeholder="Название папки" maxLength={30} value={folder.name} onChange={e=>setFolder({...folder,name:e.target.value})}/>
    <div className="nx-book-list">{chats.map(c=><label key={c.id}><input type="checkbox" checked={folder.chats.includes(c.id)} onChange={e=>setFolder({...folder,chats:e.target.checked?[...folder.chats,c.id]:folder.chats.filter(id=>id!==c.id)})}/>{c.title}</label>)}</div>
    <button className="nx-save" disabled={busy||!clean||!folder.chats.length||book.folders.some(f=>f.id!==folder.id&&f.name.toLowerCase()===clean.toLowerCase())} onClick={async()=>{if(await edit(b=>{const f={...folder,name:clean};const i=b.folders.findIndex(v=>v.id===f.id);if(i<0)b.folders.push(f);else b.folders[i]=f}))setFolder(undefined)}}>Сохранить</button>
    {book.folders.some(f=>f.id===folder.id)&&<button disabled={busy} onClick={async()=>{if(await edit(b=>{b.folders=b.folders.filter(f=>f.id!==folder.id)}))setFolder(undefined)}}>Удалить папку, оставить чаты</button>}
   </>:item?<><textarea autoFocus aria-label="Текст" placeholder="Текст" rows={4} value={item.text} onChange={e=>setItem({...item,text:e.target.value})}/>
    {item.at!==undefined?<><input type="datetime-local" aria-label="Когда" value={item.at?local(item.at):''} onChange={e=>setItem({...item,at:Date.parse(e.target.value)||0})}/>
     <div className="nx-book-tabs"><button onClick={()=>setItem({...item,at:Date.now()+3600000})}>Через час</button><button onClick={()=>{const d=new Date();d.setDate(d.getDate()+1);setItem({...item,at:d.setHours(9,0,0,0)})}}>Завтра в 9:00</button></div>
     <small>Если Nexus закрыт, {item.kind==='send'?'сообщение отправится':'напоминание появится'} при следующем запуске на этом устройстве.</small></>:<>
     <label><input type="checkbox" checked={item.kind==='task'} onChange={e=>setItem({...item,kind:e.target.checked?'task':'note'})}/>Задача с галочкой</label>
     <input placeholder="Метка" aria-label="Метка" maxLength={32} value={item.tag||''} onChange={e=>setItem({...item,tag:e.target.value})}/></>}
    <button className="nx-save" disabled={busy||!item.text.trim()||new TextEncoder().encode(item.text).length>16000||(item.at!==undefined&&item.at<=Date.now())} onClick={async()=>{if(await edit(b=>b.items.unshift({...item,text:item.text.trim()}))){after.current?.();after.current=undefined;setItem(undefined)}}}>{item.kind==='send'?'Запланировать':'Сохранить'}</button>
   </>:<>
    <div className="nx-book-tabs">{(Object.keys(tabs) as Page[]).map(k=><button key={k} aria-pressed={page===k} onClick={()=>setPage(k)}>{tabs[k]}</button>)}</div>
    {page==='folders'?<><button className="nx-save" onClick={()=>setFolder({id:uid(),name:'',chats:[]})}>Создать папку</button>
     <div className="nx-book-list">{book.folders.map(f=><button key={f.id} onClick={()=>setFolder(f)}>{f.name} <small>{f.chats.length}</small></button>)}</div></>:<>
     {page==='notes'?<><input aria-label="Искать заметки" placeholder="Текст или метка" value={query} onChange={e=>setQuery(e.target.value)}/><button className="nx-save" onClick={()=>compose('note','')}>Добавить заметку</button></>:<label><input type="checkbox" checked={book.delay} disabled={busy} onChange={()=>void edit(b=>{b.delay=!b.delay})}/>Давать 5 секунд на отмену отправки текста</label>}
     {page==='later'&&owner&&api?.outgoingTimer&&<Timer owner={owner} chats={chats}/>}
     <div className="nx-book-list">{!visible.length&&<small>{page==='notes'?'Добавьте заметку или сохраните сообщение из чата':'Здесь появятся напоминания и отложенные сообщения'}</small>}
      {visible.map(i=><article key={i.id}>
       {(i.kind==='task'||i.kind==='reminder')&&<input type="checkbox" aria-label="Выполнено" checked={!!i.done} disabled={busy} onChange={async()=>{if(await edit(b=>{b.items.find(v=>v.id===i.id)!.done=!i.done})&&notice?.id===i.id)setNotice(undefined)}}/>}
       <div><small>{i.at?(i.kind==='send'?'Отправка':'Напоминание')+' · '+dateLabel(i.at):i.tag?'#'+i.tag:''} {chats.find(c=>c.id===i.chat)?.title}</small>
       <p style={{textDecoration:i.done?'line-through':''}}>{i.text}</p>{i.claimed&&<strong>Проверьте отправку в чате. Автоповтор отключён.</strong>}</div>
       <button aria-label="Удалить" disabled={busy} onClick={async()=>{if(await remove(i.id)&&notice?.id===i.id)setNotice(undefined)}}><Icon name="trash" size={17}/></button>
      </article>)}</div>
    </>}
    {api?.syncOrganizer&&<><button className="nx-sync" disabled={busy} onClick={()=>void sync()}><Icon name="refresh" size={16}/> Синхронизировать</button>
     <small role="status">{syncStatus||'Папки, заметки, задачи и черновики чатов передаются в зашифрованном виде. Нажмите на каждом устройстве. Очередь и напоминания остаются здесь.'}</small></>}
   </>}
  </section></div>;
 const alert=owner&&!modal&&(error||notice&&book)&&<div className="nx-remind" role="status"><Icon name="bell"/><span>{error||notice?.text}</span><button disabled={busy} onClick={async()=>{if(error){setError('');return}if(notice&&await edit(b=>{b.items.find(v=>v.id===notice.id)!.done=true}))setNotice(undefined)}}>Готово</button></div>
 return {bar,modal,alert,selected,compose,undo,enabled:!!book,delaying:!!book?.delay,delay,busy};
}

function Timer({owner,chats}:{owner:string,chats:Chat[]}){
 const [id,choose]=useState(''),[current,show]=useState<number>(),[next,setNext]=useState<number>();
 const [saving,setSaving]=useState(false),[error,setError]=useState(false),[retry,reload]=useState(0);
 useEffect(()=>{
  let active=true;show(undefined);setNext(undefined);setError(false);
  if(id&&api?.outgoingTimer)void api.outgoingTimer(owner,id).then(n=>{
    if(active){show(n);setNext(n)}
  }).catch(()=>{if(active)setError(true)});
  return ()=>{active=false};
 },[owner,id,retry]);
 async function save(){
  if(!id||saving||next===undefined||!api?.outgoingTimer)return;
  setSaving(true);setError(false);
  try{const actual=await api.outgoingTimer(owner,id,next);show(actual);setNext(actual)}
  catch{setError(true)}
  finally{setSaving(false)}
 }
 return <details className="nx-timer">
  <summary>Автоудаление моих сообщений</summary>
  <div>
   <small>Только новые сообщения в выбранном чате. Nexus удалит их у всех. Уже сохранённые копии останутся у получателей.</small>
   <select aria-label="Чат для таймера" disabled={saving} value={id} onChange={e=>{show(undefined);setNext(undefined);choose(e.target.value)}}>
    <option value="">Выбрать чат</option>
    {chats.filter(c=>c.canSend&&c.kind!=='system'&&c.kind!=='official').map(c=><option key={c.id} value={c.id}>{c.title}</option>)}
   </select>
   {error?<button onClick={()=>reload(v=>v+1)}>Таймер недоступен · Обновить</button>:id&&current===undefined?<small>Проверка…</small>:id&&<>
    <select value={next} aria-label="Срок удаления" disabled={saving} onChange={e=>setNext(Number(e.target.value))}>
     <option value="0">Выключено</option><option value="1">Через сутки</option><option value="7">Через неделю</option><option value="30">Через 30 дней</option>
    </select>
    {next!==current&&<><small>Изменения не отменяют уже назначенное удаление.</small><button className="nx-save" disabled={saving} onClick={()=>void save()}>Применить</button></>}
   </>}
  </div>
 </details>
}
