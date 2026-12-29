import {test,expect} from '@playwright/test';
test.beforeEach(async({page})=>{
 await page.addInitScript(()=>{
   const chats=[{id:'a',title:'Мария',kind:'direct',unread:20,canSend:true},{id:'b',title:'Коля',kind:'direct',unread:0,canSend:true}];
   const rows=Array.from({length:64},(_,i)=>({id:'m'+i,seq:i+1,senderId:'u',mine:false,chatId:'a',status:'sent',createdAt:new Date().toISOString(),text:'Письмо '+i}));
   const out:string[]=[];let book='',days=0;
   Object.assign(window,{__sent:out,nexus:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'me',username:'fixture'}}),
     listChats:async()=>chats,messages:async(id:string)=>id==='a'?rows:[],getOrganizer:async()=>book,
     syncOrganizer:async()=>book||JSON.stringify({folders:[],items:[],delay:false}),outgoingTimer:async(_o:string,_id:string,n?:number)=>{if(n!==undefined)days=n;return days},
     saveOrganizer:async(_:string,s:string)=>{book=s;return true},sendScheduled:async(_:string,id:string,text:string)=>{out.push(text);return {...rows[0],chatId:id,id:'sent',text,mine:true}}}});
 });
 await page.goto('/');await page.getByRole('button',{name:'Открыть чат Мария'}).click();
});
test('reading position, folders, tasks and delayed cancellation',async({page})=>{
 const button=(name:string)=>page.getByRole('button',{name,exact:true});
 await expect(button('В конец переписки, новых: 20')).toBeVisible();
 await expect(page.locator('[data-message-id=m44]')).toBeInViewport();
 await button('Открыть чат Коля').click();await button('Открыть чат Мария').click();
 await expect(page.locator('[data-message-id=m44]')).toBeInViewport();
 await button('В конец переписки, новых: 20').click();
 await expect(page.locator('[data-message-id=m63]')).toBeInViewport();
 await button('Папки и заметки').click();await button('Создать папку').click();
 await page.getByLabel('Название папки').fill('Работа');
 await page.getByRole('checkbox',{name:'Мария'}).check();await button('Сохранить').click();
 await button('Заметки').click();await button('Добавить заметку').click();
 await page.getByLabel('Текст',{exact:true}).fill('Заказать билеты');
 await page.getByLabel('Задача с галочкой').check();await button('Сохранить').click();
 await page.getByLabel('Выполнено').check();await expect(page.getByLabel('Выполнено')).toBeChecked();
 await button('Позже').click();await page.getByLabel(/Давать 5 секунд/).check();await page.getByRole('dialog').getByLabel('Закрыть').click();
 await button('Работа').click();await expect(button('Открыть чат Коля')).toHaveCount(0);
 await page.getByLabel('Текст сообщения',{exact:true}).fill('Тест отмены');
 await button('Отправить сообщение').click();await button('Отменить').click();
 await expect(page.getByLabel('Текст сообщения',{exact:true})).toHaveValue('Тест отмены');
 expect(await page.evaluate(()=>(window as any).__sent)).toEqual([]);
});
test('scheduled text survives editor and is dispatched once',async({page})=>{
 await page.getByLabel('Текст сообщения',{exact:true}).fill('Отправить завтра');
 await page.getByLabel('Отправить позже').click();
 await page.getByText('Завтра в 9:00').click();await page.getByText('Запланировать').click();
 await expect(page.getByLabel('Текст сообщения',{exact:true})).toHaveValue('');
 await page.getByText('Папки и заметки').click();await page.getByText('Позже',{exact:true}).click();
 await expect(page.getByRole('dialog').getByText('Отправить завтра')).toBeVisible();
 await page.getByLabel(/Давать 5 секунд/).check();await page.getByRole('dialog').getByLabel('Закрыть').click();
 await page.getByLabel('Текст сообщения',{exact:true}).fill('Тест');
 await page.getByLabel('Отправить сообщение',{exact:true}).click();
 await expect.poll(()=>page.evaluate(()=>(window as any).__sent),{timeout:8000}).toEqual(['Тест']);
});
test('private workspace, explicit timer confirmation and narrow layout',async({page})=>{
 await page.setViewportSize({width:1060,height:760});
 const button=(name:string)=>page.getByRole('button',{name,exact:true});
 await button('Папки и заметки').click();
 await button('Синхронизировать').click();
 await expect(page.getByRole('dialog')).toContainText('Синхронизировано');
 await button('Заметки').click();await button('Добавить заметку').click();
 await page.getByLabel('Текст',{exact:true}).fill('Отправить макеты в пятницу');
 await page.getByLabel('Метка').fill('Работа');
 await page.getByLabel('Задача с галочкой').check();
 await button('Сохранить').click();
 await expect(page.getByLabel('Выполнено')).toBeVisible();
 const inside=async()=>expect(await page.getByRole('dialog').evaluate(el=>{
  const rect=el.getBoundingClientRect();
  const tabs=el.querySelector('.nx-book-tabs')!.getBoundingClientRect();
  return tabs.top>=rect.top&&tabs.bottom<=rect.bottom&&tabs.left>=rect.left&&tabs.right<=rect.right;
 })).toBe(true);
 await inside();
 await page.screenshot({path:'evidence/nexus-organizer.png'});
 await button('Позже').click();await page.getByText('Автоудаление моих сообщений').click();
 await page.getByLabel('Чат для таймера').selectOption({label:'Мария'});
 await expect(page.getByLabel('Срок удаления')).toHaveValue('0');
 await page.getByLabel('Срок удаления').selectOption('7');
 await page.screenshot({path:'evidence/nexus-expiry.png'});
 await button('Применить').click();
 await expect(button('Применить')).toHaveCount(0);
 await page.getByRole('dialog').getByLabel('Закрыть').click();
 await page.getByLabel('Текст сообщения',{exact:true}).fill('Увидимся завтра в девять?');
 await button('Отправить позже').click();
 await page.getByText('Завтра в 9:00').click();
 await inside();
 await page.screenshot({path:'evidence/nexus-schedule.png'});
 await expect(button('Запланировать')).toBeEnabled();
});
test('a clock wake-up a day before the deadline never sends early',async({page})=>{
 const start=new Date('2032-05-01T10:00:00Z');
 await page.clock.install({time:start});
 await page.getByLabel('Текст сообщения',{exact:true}).fill('Только послезавтра');
 await page.getByLabel('Отправить позже').click();
 const value=await page.evaluate(()=>{
  const d=new Date(Date.now()+48*3600000);
  return new Date(d.getTime()-d.getTimezoneOffset()*60000).toISOString().slice(0,16)
 });
 await page.getByLabel('Когда',{exact:true}).fill(value);
 await page.getByText('Запланировать').click();
 await expect(page.getByLabel('Текст сообщения',{exact:true})).toHaveValue('');
 await page.clock.fastForward(24*3600000+1000);
 expect(await page.evaluate(()=>(window as any).__sent)).toEqual([]);
 await page.clock.fastForward(24*3600000);
 await expect.poll(()=>page.evaluate(()=>(window as any).__sent)).toEqual(['Только послезавтра']);
 await page.clock.fastForward(3600000);
 expect(await page.evaluate(()=>(window as any).__sent)).toEqual(['Только послезавтра']);
});
