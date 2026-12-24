import {test as base,expect,type Page} from '@playwright/test';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`});await use(await context.newPage())}finally{await browser.close()}}});
const png=Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAACeElEQVR4nO2U2VJTURBF98c4IAEnFNTgjAPOJUIcEHCIgAP+SEAcQRxBHPGj/JP2vCSVQgl9z93d5+HmYXWdh5uqtfZDsGWoJkUGqQVSg61Ds1JksO3arBSZMMCcFBlsH56TIoOO4WdSZNAxEh4FBjtG5qXIoLMyL170lMpqvJxQqjwXa7KEr8fazXSAPOFeQ6Dr+guxgBlfx8IT3eGwsYivw3ZF942XwsQyvjEC0Rc7w2HiMQDTF7tuvhIWHvF1WM7tAXbfei0sPAdgOWNPOCw8B2A5Y+/oG2HhOQDL2W2AP79rmXEZoGd0QZjEhGYehuiLfbcXhInHAEzfMMCiMPEZgOeL/WOLwsRjAKYvesfeChOPAZi+6B0PDyIbSZc6+xpsFrjZt0xf9I0vCROPAZi+ODCxJEw8BmD64uDEO2Hi8R/A9G0PcOjOe2HiMQDTF+VwmHgMwPRF+e4HYWMaT3ZFfzhsLAdgu+LwvY9iQauI2tXKhrT6nYVnkgFiMRngyP1PYgUz3soRR8OxhBFv6Ydj1c9iTZ54azeXAWJH8PDC8eqyWNPVX22gCW/+3toNJx4siwXNESwsPMMAK8LEIvzfIXi+ODm5Igw8wtfD8MbA5BfJS4r4OnndMTAVHjlIGd8YIYc/Tk2tSiypw5uJbcDp6VWJIXXw/4jpwJnpr5KV1KGtyNqSeYDUgewRcPbhN8lC6jgNWXowGI6W1GFZ0DZh8NF30ZI6KtMAyiacC0dD6qAYNF04//iHaEgdE4Omqz3AhSc/RUPqmBg0XbgYjobUMTFounBp5pdoSB0Tg6arPcDlmTXRkDomBk0XrjxdEw2pY2LQdP0FUIR0bZGn464AAAAASUVORK5CYII=','base64');
async function fixture(page:Page,opts:{count?:number;failAt?:number;slow?:boolean}={}){
 await page.addInitScript(opts=>{
  const me={id:'me',username:'anna',displayName:'Анна'},alice={id:'one',username:'alice',displayName:'Алиса',verified:true},bob={id:'two',username:'bobby',displayName:'Боб'},official={id:'00000000000000000000000000',username:'nexus',displayName:'Nexus',official:true};
  let saved:any[]=[{...alice,alias:'Подруга'}],photos=Array.from({length:opts.count??2},(_,i)=>'p'+i),counter=0;const calls:any[]=[];
  Object.defineProperty(window,'__profileBatchCalls',{get:()=>calls});
  Object.defineProperty(window,'nexus',{value:{
   status:async()=>({authenticated:true,cryptoReady:true,user:me}),
   listChats:async()=>[{id:'r1',kind:'direct',title:alice.displayName,peer:alice,unread:0,canSend:true},{id:'r2',kind:'direct',title:bob.displayName,peer:bob,unread:0,canSend:true},{id:'o',kind:'official',title:'Nexus',peer:official,unread:0}],
   messages:async()=>[],getAppearance:async()=>({appearance:null}),listDevices:async()=>[],getProfile:async()=>me,
   listProfilePhotos:async()=>photos,
   addProfilePhoto:async(p:any)=>{if(p.owner!=='me'||p.confirmed!==true||p.mime!=='image/jpeg'||p.bytes[0]!==255||p.bytes[1]!==216)throw Error('bad photo');counter++;calls.push(['upload',counter,p.bytes.byteLength]);if(opts.slow)await new Promise(r=>setTimeout(r,700));if(opts.failAt===counter)throw Error('Соединение потеряно');photos=['new'+counter,...photos];return me},
   listContacts:async()=>saved,searchUsers:async(q:string)=>{calls.push(['search',q]);return[bob]},getUserProfile:async(id:string)=>id==='two'?bob:alice,
   addContact:async(id:string,alias:string)=>{calls.push(['add',id,alias]);saved=[...saved.filter(x=>x.id!==id),{...(id==='one'?alice:bob),alias}];return true},
   deleteContact:async(id:string)=>{calls.push(['delete',id]);saved=saved.filter(x=>x.id!==id);return true},
   lookupProfileLink:async(n:string)=>{calls.push(['lookup',n]);return bob},createDirectChat:async()=>{calls.push(['create']);return{id:'r2',kind:'direct',title:bob.displayName,peer:bob,unread:0}}
  }});
 },opts);
 await page.setViewportSize({width:1280,height:820});await page.goto('/');
}
const photoFile=(name:string)=>({name,mimeType:'image/png',buffer:png});
test('multi-photo preview, order and explicit upload in profile; gallery bound to server limit',async({isolatedPage:page})=>{
 await fixture(page,{count:18});await page.getByRole('button',{name:'Профиль',exact:true}).click();
 await expect(page.getByRole('button',{name:'Фото профиля (18)'})).toBeEnabled();
 const input=page.getByLabel('Выбрать фотографии профиля');
 await input.setInputFiles([photoFile('one.png'),photoFile('two.png'),photoFile('three.png')]);const bad=page.getByRole('dialog',{name:'Добавить фотографии профиля'});await expect(bad.getByRole('alert')).toContainText('Свободно мест: 2');await bad.getByRole('button',{name:'Отмена'}).click();
 const malformed=Buffer.from(png);malformed.writeUInt32BE(50000,16);await input.setInputFiles([{name:'huge.png',mimeType:'image/png',buffer:malformed}]);await expect(bad.getByRole('alert')).toContainText('размер');await bad.getByRole('button',{name:'Отмена'}).click();
 await input.setInputFiles([photoFile('one.png'),photoFile('two.png')]);await expect(bad.getByAltText('Предпросмотр фото 2')).toBeVisible();await bad.getByRole('button',{name:'Переместить фото 2 раньше'}).click();await expect(bad.getByText('1. two.png')).toBeVisible();expect(await page.evaluate(()=> (window as any).__profileBatchCalls)).toEqual([]);
 await bad.getByRole('button',{name:'Подтвердить загрузку (2)'}).click();await expect(bad.getByRole('status')).toContainText('Подтверждено: 2 из 2');await bad.getByRole('button',{name:'Готово'}).click();await expect(page.getByRole('button',{name:'Фото профиля (20)'})).toBeEnabled();await expect(page.getByRole('button',{name:'Добавить фото',exact:true})).toBeDisabled();expect((await page.evaluate(()=> (window as any).__profileBatchCalls)).map((c:any)=>c.slice(0,2))).toEqual([['upload',1],['upload',2]]);
});
test('batch stops after an ambiguous failure without retrying remaining media',async({isolatedPage:page})=>{
 await fixture(page,{failAt:2});await page.getByRole('button',{name:'Профиль',exact:true}).click();await expect(page.getByRole('button',{name:'Фото профиля (2)'})).toBeEnabled();await page.getByLabel('Выбрать фотографии профиля').setInputFiles([photoFile('one.png'),photoFile('two.png'),photoFile('three.png')]);const d=page.getByRole('dialog',{name:'Добавить фотографии профиля'});await d.getByRole('button',{name:'Подтвердить загрузку (3)'}).click();await expect(d.getByRole('alert')).toContainText('не подтверждён');await expect(d.getByRole('alert')).toContainText('Подтверждено: 1 из 3');await expect(d.getByRole('button',{name:/Подтвердить загрузку/})).toHaveCount(0);expect((await page.evaluate(()=> (window as any).__profileBatchCalls)).map((c:any)=>c.slice(0,2))).toEqual([['upload',1],['upload',2]]);
});
test('contacts include direct peers but not official account, filter locally, existing chat opens without creation, and only strict profile links resolve',async({isolatedPage:page})=>{
 await fixture(page);await page.getByRole('button',{name:'Контакты',exact:true}).click();const d=page.getByRole('dialog',{name:'Контакты Nexus'});await expect(d.getByRole('button',{name:'Подруга'})).toBeVisible();await expect(d.getByRole('button',{name:'Боб',exact:true})).toBeVisible();await expect(d.getByRole('button',{name:'Nexus',exact:true})).toHaveCount(0);await expect(d.getByRole('button',{name:'Добавить в контакты bobby'})).toBeVisible();
 const q=d.getByRole('textbox',{name:'Поиск нового контакта'});await q.fill('Боб');await expect(d.getByRole('button',{name:'Подруга'})).toHaveCount(0);await expect(d.getByRole('button',{name:'Боб',exact:true})).toBeVisible();await d.getByRole('button',{name:'Написать bobby'}).click();await expect(page.locator('.chat-person')).toContainText('Боб');expect(await page.evaluate(()=> (window as any).__profileBatchCalls)).toEqual([]);
 await page.getByRole('button',{name:'Контакты',exact:true}).click();await q.fill('https://evil.test/u/bobby');await d.getByRole('button',{name:'Найти'}).click();await expect(d.getByRole('alert')).toContainText('Разрешена только ссылка');expect(await page.evaluate(()=> (window as any).__profileBatchCalls)).toEqual([]);
 await q.fill('nexus://u/bobby');await d.getByRole('button',{name:'Открыть профиль'}).click();await expect(page.getByRole('region',{name:'Профиль собеседника'})).toBeVisible();expect(await page.evaluate(()=> (window as any).__profileBatchCalls)).toEqual([['lookup','bobby']]);
});

test('stop request prevents subsequent profile photo uploads',async({isolatedPage:page})=>{
 await fixture(page,{slow:true});await page.getByRole('button',{name:'Профиль',exact:true}).click();
 await expect(page.getByRole('button',{name:'Фото профиля (2)'})).toBeEnabled();await page.getByLabel('Выбрать фотографии профиля').setInputFiles([photoFile('one.png'),photoFile('two.png')]);const d=page.getByRole('dialog',{name:'Добавить фотографии профиля'});await d.getByRole('button',{name:'Подтвердить загрузку (2)'}).click();await expect.poll(()=>page.evaluate(()=> (window as any).__profileBatchCalls.length)).toBe(1);await d.getByRole('button',{name:'Остановить после текущей'}).click();await expect(d.getByRole('status')).toContainText('Подтверждено: 1 из 2');expect((await page.evaluate(()=> (window as any).__profileBatchCalls)).map((c:any)=>c.slice(0,2))).toEqual([['upload',1]]);
});
