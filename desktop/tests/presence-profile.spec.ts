import {test as base,expect,type Page} from '@playwright/test';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`});await use(await context.newPage())}finally{await browser.close()}}});
async function fixture(page:Page,invite=false){
 await page.addInitScript(({invite})=>{
  const me={id:'me',username:'anna',displayName:'Анна'},peer={id:'peer',username:'peer',displayName:'Проверенный собеседник',verified:true,official:false},other={id:'other',username:'other',displayName:'Другой',verified:false};
  const calls:any[]=[];let mode='online',link=invite?'peer':null,photos=['photo1','photo2'],current={...me};
  const users=[me,peer,other];let privacy={privacy:'contacts',allow:['peer'],never:[] as string[]};
  const pixel=Uint8Array.from(atob('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLttAAAAABJRU5ErkJggg=='),c=>c.charCodeAt(0));
  Object.defineProperty(window,'__presenceCalls',{get:()=>calls});
  Object.defineProperty(window,'__presenceMode',{set:v=>mode=v});
  Object.defineProperty(window,'nexus',{value:{
   status:async()=>({authenticated:true,cryptoReady:true,user:me}),
   listChats:async()=>[{id:'room',kind:'direct',title:peer.displayName,peer,verified:true,unread:0,canSend:true},{id:'otherroom',kind:'direct',title:other.displayName,peer:other,unread:0,canSend:true}],
   messages:async()=>[],getAppearance:async()=>({appearance:null}),
   getProfile:async()=>current,getUserProfile:async(id:string)=>users.find(u=>u.id===id),
   listDevices:async()=>[],searchUsers:async()=>[other],getPresencePrivacy:async()=>privacy,setPresencePrivacy:async(p:any)=>{calls.push(['privacy',p]);privacy=p;return p},
   presenceSnapshot:async(cid:string)=>{calls.push(['snapshot',cid]);const expiry=Date.now()+6000;return cid==='room'&&mode==='online'?{presence:{userId:peer.id,status:'online',expiresAt:expiry},typing:null}:cid==='room'&&mode==='typing'?{presence:null,typing:{userId:peer.id,kind:'voice',expiresAt:expiry}}:{presence:null,typing:null}},
   sendTyping:async(cid:string,kind:string)=>{calls.push(['typing',cid,kind]);return true},
   listProfilePhotos:async(uid:string)=>{calls.push(['photos',uid]);return uid===me.id?photos:[]},
   getProfilePhoto:async(uid:string,mid:string)=>{calls.push(['photo',uid,mid]);return{mime:'image/png',bytes:pixel}},
   changeProfilePhoto:async(p:any)=>{calls.push(['change',p]);photos=p.remove?photos.filter(id=>id!==p.photoId):[p.photoId,...photos.filter(id=>id!==p.photoId)];return current},
   takeProfileLink:async()=>{const p=link;link=null;return p},lookupProfileLink:async(name:string)=>{calls.push(['lookup',name]);return peer},
  }});
 },{invite});
}
test('real UI renders server-confirmed status, genuine ordinary badge, typing lifecycle and privacy exception update',async({isolatedPage:page})=>{
 await fixture(page);await page.setViewportSize({width:1280,height:820});await page.goto('/');
 await page.getByRole('button',{name:'Открыть чат Проверенный собеседник'}).click();
 await expect(page.locator('.chat-subtitle')).toContainText('в сети');
 await page.getByRole('textbox',{name:'Текст сообщения'}).fill('Привет');
 await expect.poll(()=>page.evaluate(()=> (window as any).__presenceCalls.some((c:any)=>c[0]==='typing'&&c[1]==='room'&&c[2]==='text'))).toBe(true);
 await page.getByRole('textbox',{name:'Текст сообщения'}).fill('');
 await expect.poll(()=>page.evaluate(()=> (window as any).__presenceCalls.some((c:any)=>c[0]==='typing'&&c[1]==='room'&&c[2]==='none'))).toBe(true);
 await page.evaluate(()=>{(window as any).__presenceMode='typing'});
 await expect(page.locator('.chat-subtitle')).toContainText('записывает голосовое');
 await page.getByRole('button',{name:'Открыть чат Другой'}).click();await expect(page.locator('.chat-subtitle')).not.toContainText('записывает');
 await page.getByRole('button',{name:'Открыть чат Проверенный собеседник'}).click();await page.locator('.chat-person').click();
 const profile=page.getByRole('region',{name:'Профиль собеседника'});await expect(profile.getByRole('button',{name:'Написать сообщение'})).toBeEnabled();await expect(profile.getByRole('button',{name:'Что значит галочка'})).toBeVisible();
 await profile.getByRole('button',{name:'Что значит галочка'}).click();await expect(page.getByRole('dialog',{name:'Подтверждённый аккаунт'})).toBeVisible();await page.getByRole('button',{name:'Понятно'}).click();
 await profile.getByRole('button',{name:'Закрыть профиль'}).click();
 await page.getByRole('button',{name:'Настройки',exact:true}).click();
 const panel=page.locator('#settings-presence');await expect(panel.getByText('Кто видит точное время визита')).toBeVisible();
 await panel.getByRole('radio',{name:'Никто'}).check();await panel.getByRole('textbox',{name:'Поиск исключения приватности'}).fill('oth');
 await panel.getByRole('button',{name:'Другой @other'}).click();await panel.getByRole('button',{name:'Сохранить приватность'}).click();
 await expect(panel.getByRole('status')).toContainText('сохранены сервером');
 expect(await page.evaluate(()=> (window as any).__presenceCalls.filter((c:any)=>c[0]==='privacy'))).toEqual([['privacy',{privacy:'nobody',allow:['peer'],never:['other']}]]);
});
test('profile gallery changes only after confirmation and profile invite requires explicit open',async({isolatedPage:page})=>{
 await fixture(page,true);await page.setViewportSize({width:1280,height:820});await page.goto('/');
 const invitation=page.getByRole('dialog',{name:'Открыть профиль по ссылке'});await expect(invitation).toBeVisible();
 expect(await page.evaluate(()=> (window as any).__presenceCalls.filter((c:any)=>c[0]==='lookup'))).toEqual([]);
 await invitation.getByRole('button',{name:'Открыть профиль'}).click();await expect(page.getByRole('region',{name:'Профиль собеседника'})).toBeVisible();
 await page.getByRole('button',{name:'Профиль',exact:true}).click();
 await page.getByRole('button',{name:'Фото профиля (2)'}).click();
 const dialog=page.getByRole('dialog',{name:'Галерея фотографий профиля'});await expect(dialog.getByText('1/2 · Основное')).toBeVisible();
 await dialog.getByRole('button',{name:'Следующее'}).click();await dialog.getByRole('button',{name:'Сделать основным'}).click();
 expect(await page.evaluate(()=> (window as any).__presenceCalls.filter((c:any)=>c[0]==='change'))).toEqual([]);
 await dialog.getByRole('button',{name:'Подтвердить изменение фото'}).click();await expect(dialog.getByText('1/2 · Основное')).toBeVisible();
 expect(await page.evaluate(()=> (window as any).__presenceCalls.filter((c:any)=>c[0]==='change'))).toEqual([['change',{owner:'me',photoId:'photo2',remove:false,confirmed:true}]]);
 await dialog.getByRole('button',{name:'Закрыть галерею'}).click();
});
