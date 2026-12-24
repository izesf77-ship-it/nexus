import {useEffect,useRef,useState} from 'react';
import type {NexusClient,PresencePrivacy,PresenceSnapshot,User} from './client';
import {Icon} from './icons';
type TypingKind='text'|'voice'|'photo'|'none';
export function usePresence(client:NexusClient|undefined,account:string|undefined,enabled:boolean,cid:string|null){
 const [value,setValue]=useState<{scope:string;snapshot:PresenceSnapshot}|null>(null),scope=(account||'')+'|'+(cid||''),setSnapshot=(p:PresenceSnapshot|null)=>setValue(p?{scope,snapshot:p}:null),generation=useRef(0),last=useRef<{c:string;k:TypingKind;at:number}|null>(null),stop=useRef<number|undefined>(undefined);
 useEffect(()=>{const gen=++generation.current;setSnapshot(null);if(!enabled||!account||!client?.presenceSnapshot)return;let busy=false;const poll=async()=>{if(busy)return;busy=true;try{const p=await client.presenceSnapshot!(cid);if(generation.current===gen)setSnapshot(p)}catch{if(generation.current===gen)setSnapshot(null)}finally{busy=false}};void poll();const t=setInterval(poll,1500);return()=>{generation.current++;clearInterval(t);setSnapshot(null);if(stop.current)clearTimeout(stop.current);if(last.current){void client.sendTyping?.(last.current.c,'none').catch(()=>{});last.current=null}}},[client,account,enabled,cid]);
 function send(kind:TypingKind){
  if(!enabled||!cid||!client?.sendTyping)return;
  // Do not infer input from a stored draft. Only call this hook on a genuine
  // composer input event or active picker/recording lifecycle.
  const at=Date.now();if(stop.current)clearTimeout(stop.current);
  if(kind==='none'){if(last.current){void client.sendTyping(last.current.c,'none').catch(()=>{});last.current=null;}return}
  if(!last.current||last.current.c!==cid||last.current.k!==kind||at-last.current.at>=2000){void client.sendTyping(cid,kind).catch(()=>{});last.current={c:cid,k:kind,at}}
  stop.current=window.setTimeout(()=>{if(last.current?.c===cid){void client.sendTyping?.(cid,'none').catch(()=>{});last.current=null}},4000)
 }
 return {snapshot:value?.scope===scope&&enabled?value.snapshot:null,send};
}
export function presenceLabel(p:PresenceSnapshot|null,peerId?:string){
 const now=Date.now();
 if(p?.typing&&p.typing.expiresAt>now&&(!peerId||p.typing.userId===peerId))return ({text:'печатает…',voice:'записывает голосовое…',photo:'отправляет фото…'} as const)[p.typing.kind];
 const v=p?.presence;if(!v||v.userId!==peerId||v.expiresAt<=now)return '';
 if(v.status==='online')return 'в сети';
 if(v.lastSeenAt&&Number.isFinite(Date.parse(v.lastSeenAt))){const d=new Date(v.lastSeenAt);return 'был(а) '+new Intl.DateTimeFormat('ru-RU',{day:'numeric',month:'short',hour:'2-digit',minute:'2-digit'}).format(d)}
 return v.lastSeenCoarse?({recently:'был(а) недавно',today:'был(а) сегодня',week:'был(а) на этой неделе',long_ago:'был(а) давно'} as const)[v.lastSeenCoarse]:'';
}
export function PresencePrivacyPanel({client,account}:{client:NexusClient;account?:string}){
 const [draft,setDraft]=useState<PresencePrivacy|null>(null),[people,setPeople]=useState<User[]>([]),[query,setQuery]=useState(''),[results,setResults]=useState<User[]>([]),[choice,setChoice]=useState('never'),[error,setError]=useState(''),[notice,setNotice]=useState(''),[busy,setBusy]=useState(false);
 const epoch=useRef(0);
 useEffect(()=>{const n=++epoch.current;setDraft(null);setResults([]);setPeople([]);setError('');setNotice('');if(!client.getPresencePrivacy||!account)return;client.getPresencePrivacy().then(p=>{if(epoch.current!==n)return;setDraft(p);void Promise.allSettled([...p.allow,...p.never].slice(0,20).map(id=>client.getUserProfile(id))).then(items=>{if(epoch.current===n)setPeople(items.flatMap(r=>r.status==='fulfilled'?[r.value]:[]))})}).catch(()=>{if(epoch.current===n)setError('Настройки приватности пока недоступны на этом сервере')});return()=>{epoch.current++}},[client,account])
 useEffect(()=>{let active=true;setResults([]);if(query.trim().length<3)return;const t=setTimeout(()=>void client.searchUsers(query.trim()).then(r=>{if(active)setResults(r.filter(u=>u.id!==account))}).catch(()=>{}),300);return()=>{active=false;clearTimeout(t)}},[client,query,account]);
 function add(u:User){if(!draft||draft.allow.length+draft.never.length>=500||u.id===account)return;setPeople(p=>[u,...p.filter(x=>x.id!==u.id)]);setDraft({...draft,allow:choice==='allow'?[...draft.allow.filter(x=>x!==u.id),u.id]:draft.allow.filter(x=>x!==u.id),never:choice==='never'?[...draft.never.filter(x=>x!==u.id),u.id]:draft.never.filter(x=>x!==u.id)});setQuery('')}
 async function save(){if(!draft||!client.setPresencePrivacy)return;const n=epoch.current;setBusy(true);setError('');setNotice('');try{const confirmed=await client.setPresencePrivacy(draft);if(epoch.current===n){setDraft(confirmed);setNotice('Настройки сохранены сервером')}}catch(e){if(epoch.current===n)setError(String(e))}finally{if(epoch.current===n)setBusy(false)}}
 return <section className="settings-card" id="settings-presence"><h2><Icon name="lock" size={18}/> Приватность присутствия</h2>{error&&<p role="alert" className="alert">{error}</p>}{notice&&<p role="status">{notice}</p>}{draft?<><p className="muted">Кто может видеть точное время последнего визита. В режиме «Никто» точное время скрыто, но сервер по-прежнему может показать «в сети» и приблизительное время. Исключения имеют приоритет.</p><fieldset disabled={busy}><legend>Кто видит точное время визита</legend>{([['all','Все'],['contacts','Мои контакты'],['nobody','Никто']] as const).map(([v,label])=><label key={v} className="presence-option"><input type="radio" name="presence-privacy" checked={draft.privacy===v} onChange={()=>setDraft({...draft,privacy:v})}/>{label}</label>)}</fieldset>{(['allow','never'] as const).map(k=><div key={k}><h3>{k==='allow'?'Всегда показывать':'Никогда не показывать'}</h3>{!draft[k].length?<p className="muted">Нет исключений</p>:draft[k].map(uid=><div className="setting-row" key={uid}><span>{people.find(p=>p.id===uid)?.displayName||people.find(p=>p.id===uid)?.username||uid}</span><button className="secondary" disabled={busy} onClick={()=>setDraft({...draft,[k]:draft[k].filter(x=>x!==uid)})}>Убрать</button></div>)}</div>)}<label>Добавить исключение<select disabled={busy} value={choice} onChange={e=>setChoice(e.target.value)}><option value="never">Никогда</option><option value="allow">Всегда</option></select></label><input disabled={busy} placeholder="Поиск пользователя" aria-label="Поиск исключения приватности" value={query} onChange={e=>setQuery(e.target.value)}/>{results.map(u=><button className="secondary" disabled={busy} key={u.id} onClick={()=>add(u)}>{u.displayName||u.username} @{u.username}</button>)}<div className="form-actions"><button className="primary" disabled={busy} onClick={()=>void save()}>Сохранить приватность</button></div></>:!error?<p className="muted">Загрузка…</p>:null}</section>
}
