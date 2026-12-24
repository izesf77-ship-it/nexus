import {test as base,expect,type Page} from '@playwright/test';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`});await use(await context.newPage())}finally{await browser.close()}}});
test('Saved Messages explicit creation and send route, distinct private account history label',async({isolatedPage:page})=>{
 await page.addInitScript(()=>{const calls:string[]=[];let exists=false;const note={id:'saved',kind:'saved',title:'Избранное',unread:0,canSend:true};const notes:any[]=[];Object.defineProperty(window,'__savedCalls',{get:()=>calls});Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'me',username:'fixture',displayName:'Тест'}}),listChats:async()=>exists?[note]:[],savedMessages:async()=>{calls.push('saved route');exists=true;return note},messages:async(id:string)=>{if(id!=='saved')throw Error('wrong chat');return [...notes]},sendMessage:async(id:string,text:string)=>{if(id!=='saved')throw Error('wrong chat');calls.push('send saved');const m={id:'msg',chatId:id,text,senderId:'me',senderName:'Me',mine:true,status:'sent',seq:1,createdAt:'2026-12-24T11:00:00Z'};notes.push(m);return m},getAppearance:async()=>({appearance:null})}})});
 await page.setViewportSize({width:1280,height:820});await page.goto('/');
 await page.getByRole('button',{name:'Новый чат'}).click();await page.getByRole('button',{name:'Избранное',exact:true}).click();
 await expect(page.getByRole('heading',{name:'Избранное',exact:true})).toBeVisible();
 await expect(page.getByText('Избранное защищено ключом аккаунта. Историю можно восстановить на другом своём устройстве.')).toBeVisible();
 await page.getByRole('textbox',{name:'Текст сообщения'}).fill('Личная заметка с ПК');await page.getByRole('button',{name:'Отправить сообщение'}).click();
 await expect(page.getByText('Личная заметка с ПК',{exact:true})).toBeVisible();
 expect(await page.evaluate(()=> (window as any).__savedCalls)).toEqual(['saved route','send saved']);
});
