import {useEffect,useMemo,useRef,useState} from 'react';
import type {Chat,NexusClient,User} from './client';
import {AvatarPhoto} from './Avatar';
import {Verified} from './ContactPanel';
import {Icon} from './icons';
type Contact=User&{alias?:string;saved:boolean;inDialogue:boolean};
export function profileLinkUsername(value:string):string|null{
 if(typeof value!=='string'||value.length>150)return null;
 value=value.trim();if(/[\x00-\x20\x7f]/.test(value))return null;
 const m=/^(?:nexus:\/\/u\/|https:\/\/nexus\.valhalla\.zoomix-one\.ru\/u\/)([a-z0-9_]{3,32})$/i.exec(value);
 return m&&m[0]===value?m[1].toLowerCase():null;
}
export function ContactsPanel({client,onClose,onProfile,onMessage,chats=[],owner}:{client:NexusClient;onClose:()=>void;onProfile:(u:User)=>void;onMessage:(u:User)=>void;chats?:Chat[];owner?:string}){
 const [saved,setSaved]=useState<(User&{alias?:string})[]>([]),[query,setQuery]=useState(''),[results,setResults]=useState<User[]>([]),[alias,setAlias]=useState(''),[editing,setEditing]=useState<User|null>(null),[remove,setRemove]=useState<User|null>(null),[busy,setBusy]=useState(false),[error,setError]=useState(''),[notice,setNotice]=useState(''),[searched,setSearched]=useState(false);
 const lifetime=useRef(0),account=useRef(owner),working=useRef<symbol|null>(null),queryRef=useRef(query);account.current=owner;queryRef.current=query;
 const valid=(u:User)=>!!u.id&&u.id!==owner&&u.id!=='00000000000000000000000000'&&u.official!==true;
 const contacts=useMemo(()=>{
  const byId=new Map<string,Contact>();
  for(const chat of chats){const u=chat.peer;if(chat.kind!=='direct'||!u||!valid(u))continue;byId.set(u.id,{...u,saved:false,inDialogue:true})}
  // A fresh server contact profile takes priority over cached chat metadata.
  for(const u of saved){if(!valid(u))continue;byId.set(u.id,{...u,saved:true,inDialogue:byId.has(u.id)})}
  return [...byId.values()].sort((a,b)=>(a.alias||a.displayName||a.username).localeCompare(b.alias||b.displayName||b.username,'ru',{sensitivity:'base'}))
 },[saved,chats,owner]);
 const normalized=query.trim().replace(/^@/,'').toLowerCase();
 const filtered=contacts.filter(u=>!normalized||[u.alias,u.displayName,u.username].some(s=>s?.toLowerCase().includes(normalized)));
 async function act(f:(active:()=>boolean)=>Promise<void>){
  if(working.current)return;const task=Symbol();working.current=task;const n=lifetime.current,myOwner=owner;const active=()=>n===lifetime.current&&account.current===myOwner;
  setBusy(true);setError('');setNotice('');
  try{await f(active)}catch(e){if(active())setError(e instanceof Error?e.message:String(e))}finally{if(working.current===task)working.current=null;if(active())setBusy(false)}
 }
 const reload=()=>act(async active=>{const c=await client.listContacts();if(active())setSaved(c)});
 useEffect(()=>{lifetime.current++;working.current=null;setSaved([]);setResults([]);setEditing(null);setRemove(null);setQuery('');setSearched(false);setBusy(false);void reload();return()=>{lifetime.current++}},[client,owner]);
 async function search(){
  const raw=query.trim(),linked=profileLinkUsername(raw);
  if(linked){if(!client.lookupProfileLink){setError('Открытие ссылки недоступно');return}await act(async active=>{const u=await client.lookupProfileLink!(linked);if(!active()||queryRef.current.trim()!==raw)return;if(u.username?.toLowerCase()!==linked)throw Error('Профиль изменился');onClose();onProfile(u)});return}
  if(raw.includes('/')||raw.includes(':')||raw.includes('?')||raw.includes('#')||raw.includes('\\')){setError('Разрешена только ссылка профиля Nexus или @username');setResults([]);return}
  const q=raw.replace(/^@/,'').trim();if(q.length<3)return;
  await act(async active=>{const list=await client.searchUsers(q);if(active()&&queryRef.current.trim()===raw){setResults(list.filter(valid));setSearched(true)}})
 }
 async function save(){const target=editing;if(!target)return;await act(async active=>{if(!await client.addContact(target.id,alias.trim()))throw Error('Сервер не подтвердил сохранение контакта');if(!active())return;const c=await client.listContacts();if(active()){setSaved(c);setEditing(null);setResults([]);setQuery('');setSearched(false);setNotice('Контакт сохранён')}})}
 async function del(){const target=remove;if(!target)return;await act(async active=>{if(!await client.deleteContact(target.id))throw Error('Сервер не подтвердил удаление контакта');if(!active())return;const c=await client.listContacts();if(active()){setSaved(c);setRemove(null);setNotice('Удалён из сохранённых контактов. Переписка остаётся.')}})}
 async function copy(u:User){if(!u.username)return;try{await navigator.clipboard.writeText('@'+u.username);setNotice('Скопировано @'+u.username)}catch{setNotice('Буфер обмена недоступен')}}
 function edit(u:User,initial=''){setEditing(u);setAlias(initial);setRemove(null)}
 function profile(u:User){onClose();onProfile(u)}
 function message(u:User){if(u.blocked===true)return;onClose();onMessage(u)}
 return <div className="modal-backdrop"><section className="modal-card contacts-panel" role="dialog" aria-modal="true" aria-label="Контакты Nexus"><div className="modal-head"><h2>Контакты</h2><button className="icon-btn" aria-label="Закрыть контакты" onClick={onClose}><Icon name="close"/></button></div><p className="muted">Люди из ваших диалогов и сохранённые контакты Nexus. Адресная книга Windows не используется. Изменения сохранённых контактов синхронизируются с сервером.</p><form className="modal-search" onSubmit={e=>{e.preventDefault();void search()}}><div className="input-wrap"><Icon name="search"/><input aria-label="Поиск нового контакта" value={query} onChange={e=>{setQuery(e.target.value);setResults([]);setSearched(false);setError('')}} placeholder="Имя, @username или ссылка Nexus" maxLength={150}/></div><button className="primary" disabled={busy||query.trim().length<3}>{profileLinkUsername(query)?'Открыть профиль':'Найти'}</button></form>
 {results.length>0&&<div className="contact-list"><p className="muted">Найдено в Nexus</p>{results.map(u=><article className="contacts-row" key={u.id}><button className="avatar-link" aria-label={'Открыть найденный профиль '+u.username} onClick={()=>profile(u)}><span className="avatar"><AvatarPhoto client={client} enabled userId={u.id} version={u.avatarUrl}>{(u.displayName||u.username).slice(0,2)}</AvatarPhoto></span></button><div><button className="profile-link" onClick={()=>profile(u)}>{u.displayName||u.username}<Verified value={u.verified}/></button><span>@{u.username}</span></div><button className="icon-btn" aria-label={'Написать найденному '+u.username} disabled={u.blocked===true} onClick={()=>message(u)}><Icon name="chat"/></button><button className="icon-btn" aria-label={'Сохранить найденный контакт '+u.username} disabled={busy} onClick={()=>edit(u,saved.find(x=>x.id===u.id)?.alias||'')}><Icon name="plus"/></button></article>)}</div>}
 {searched&&!results.length&&!busy&&<p className="muted">Никого не нашли в Nexus.</p>}
 <p className="muted">Люди в контактах и диалогах · {contacts.length}</p>
 {filtered.map(u=><article className="contacts-row" key={u.id}><button className="avatar-link" aria-label={`Открыть профиль ${u.displayName||u.username}`} onClick={()=>profile(u)}><span className="avatar"><AvatarPhoto client={client} enabled userId={u.id} version={u.avatarUrl}>{(u.displayName||u.username).slice(0,2)}</AvatarPhoto></span></button><div><button className="profile-link" onClick={()=>profile(u)}>{u.alias||u.displayName||u.username}<Verified value={u.verified}/></button><span>@{u.username}{u.saved?' · Контакт':' · Диалог'}</span></div><button className="icon-btn" title="Скопировать username" aria-label={'Скопировать @'+u.username} onClick={()=>void copy(u)} disabled={!u.username}><Icon name="copy" size={17}/></button><button className="icon-btn" title="Написать" aria-label={`Написать ${u.username}`} disabled={u.blocked===true} onClick={()=>message(u)}><Icon name="chat" size={19}/></button>{u.saved?<><button className="icon-btn" title="Изменить имя" aria-label={`Изменить контакт ${u.username}`} onClick={()=>edit(u,u.alias||'')} disabled={busy}><Icon name="edit" size={18}/></button><button className="icon-btn" title="Удалить" aria-label={`Удалить контакт ${u.username}`} onClick={()=>{setRemove(u);setEditing(null)}} disabled={busy}><Icon name="trash" size={18}/></button></>:<button className="icon-btn" title="Сохранить контакт" aria-label={'Добавить в контакты '+u.username} disabled={busy} onClick={()=>edit(u)}><Icon name="plus" size={18}/></button>}</article>)}
 {!filtered.length&&!busy&&<p className="muted">{contacts.length?'Никого не нашли среди ваших контактов.':'Контактов пока нет.'}</p>}{editing&&<div className="settings-card account-extras"><h3>{editing.displayName||editing.username}</h3><label>Имя контакта<input value={alias} maxLength={64} onChange={e=>setAlias(e.target.value)} placeholder="Необязательно"/></label><div className="form-actions"><button className="secondary" disabled={busy} onClick={()=>setEditing(null)}>Отмена</button><button className="primary" disabled={busy} onClick={()=>void save()}>Сохранить контакт</button></div></div>}{remove&&<div className="settings-card"><h3>Удалить {remove.displayName||remove.username} из контактов?</h3><p className="muted">Переписка не удаляется.</p><div className="form-actions"><button className="secondary" disabled={busy} onClick={()=>setRemove(null)}>Отмена</button><button className="primary danger" disabled={busy} onClick={()=>void del()}>Удалить контакт</button></div></div>}{error&&<p role="alert" className="alert">{error}</p>}{notice&&<p role="status" className="muted">{notice}</p>}</section></div>
}
