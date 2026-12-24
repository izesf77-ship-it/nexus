import {test as base,expect,type Page,type BrowserContext} from '@playwright/test';
import {readFile,mkdir} from 'node:fs/promises';
const test=base.extend<{isolatedPage:Page;isolatedContext:BrowserContext}>({isolatedContext:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:'http://127.0.0.1:'+(process.env.NEXUS_TEST_PORT||'4173'),acceptDownloads:true});await use(context)}finally{await browser.close()}},isolatedPage:async({isolatedContext},use)=>{await use(await isolatedContext.newPage())}});
const chats=(p:Page)=>p.getByRole('button',{name:'Чаты',exact:true});
const diag=(p:Page)=>p.getByRole('dialog',{name:'Диагностика',exact:true});
test('only three quick consecutive Chats-tab clicks open diagnostics, slow taps/list clicks do not, demo has no logs',async({isolatedPage:page})=>{
 await page.setViewportSize({width:1280,height:840});
 await page.addInitScript(()=>{const calls:string[]=[];Object.defineProperty(window,'__diagnosticDemoCalls',{value:calls});Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:false,cryptoReady:false}),getDiagnosticLogs:async()=>{calls.push('get');return{entries:[],dropped:0}},clearDiagnosticLogs:async()=>{calls.push('clear');return true}}})});
 await page.goto('/');await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();
 const tab=chats(page);await tab.dblclick();await expect(diag(page)).toHaveCount(0);await page.waitForTimeout(1250);await tab.click();await expect(diag(page)).toHaveCount(0);
 await page.getByRole('button',{name:'Новости',exact:true}).click();
 await tab.click();await expect(diag(page)).toHaveCount(0);
 const other=page.locator('.conversation').first();await other.click({clickCount:3,delay:30});await expect(diag(page)).toHaveCount(0);
 await tab.click({clickCount:3,delay:40});await expect(diag(page)).toBeVisible();
 await expect(diag(page).getByText('Журнал недоступен в демо. Реальные записи не подставляются.')).toBeVisible();
 await expect(diag(page).getByRole('button',{name:'Копировать журнал'})).toBeDisabled();
 await expect(diag(page).getByRole('button',{name:'Очистить журнал'})).toBeDisabled();
 await page.keyboard.press('Escape');await expect(diag(page)).toHaveCount(0);
 await tab.click();await expect(diag(page)).toHaveCount(0);
 expect(await page.evaluate(()=>(window as any).__diagnosticDemoCalls)).toEqual([]);
});
test('real local journal fixture: filter, refresh, safe copy/export, confirmed clear and stopped polling on close',async({isolatedPage:page,isolatedContext:context})=>{
 await context.grantPermissions(['clipboard-read','clipboard-write']);await page.setViewportSize({width:1440,height:940});
 await page.addInitScript(()=>{
  const calls:string[]=[];let entries:any[]=[
   {at:1766600000000,level:'info',area:'auth',code:'auth_completed',secret:'TOKEN-SECRET'},
   {at:1766600001000,level:'warn',area:'api',code:'network',status:429,url:'https://private.example/path'},
   {at:1766600002000,level:'error',area:'mls',code:'mls_failed',status:'RAW-STATUS',privateKey:'MLSPRIVATE'},
   {at:1766600003000,level:'error',area:'api',code:'TOKEN-SECRET'},
   {at:1766600004000,level:'error',area:'RAW-ACCOUNT',code:'api_failed'}
  ];
  Object.defineProperty(window,'__diagnosticCalls',{value:calls});
  Object.defineProperty(window,'__pushDiagnostic',{value:()=>entries.push({at:1766600005000,level:'error',area:'send',code:'send_failed'})});
  Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'fixture-me',username:'fixture',displayName:'Тест'}}),listChats:async()=>[],getAppearance:async()=>({appearance:null}),getDiagnosticLogs:async()=>{calls.push('get');return{entries,dropped:entries.length?2:0}},clearDiagnosticLogs:async()=>{calls.push('clear');entries=[];return true}}});
 });
 await page.goto('/');await chats(page).click({clickCount:3,delay:40});const dialog=diag(page);await expect(dialog).toBeVisible();
 const rows=dialog.locator('.diagnostic-log-row');await expect(rows).toHaveCount(3);await expect(rows.first()).toContainText('mls_failed');
 await expect(dialog.getByText('TOKEN-SECRET')).toHaveCount(0);
 await expect(dialog.getByText('HTTP 429')).toBeVisible();
 await dialog.getByRole('button',{name:'Ошибки',exact:true}).click();await expect(rows).toHaveCount(1);await expect(rows).toContainText('mls_failed');
 await dialog.getByRole('button',{name:'Все',exact:true}).click();await dialog.getByLabel('Категория события').selectOption('api');await expect(rows).toHaveCount(1);await expect(rows).toContainText('network');
 await dialog.getByLabel('Категория события').selectOption('all');await dialog.getByLabel('Поиск по коду').fill('network');await expect(rows).toHaveCount(1);await dialog.getByLabel('Поиск по коду').fill('');
 const before=await page.evaluate(()=>(window as any).__diagnosticCalls.length);await page.evaluate(()=>(window as any).__pushDiagnostic());await dialog.getByRole('button',{name:'Обновить журнал'}).click();await expect(rows).toHaveCount(4);expect(await page.evaluate(()=>(window as any).__diagnosticCalls.length)).toBeGreaterThan(before);
 await mkdir('evidence',{recursive:true});await page.screenshot({path:'evidence/nexus-diagnostic-logs.png'});
 await dialog.getByRole('button',{name:'Копировать журнал'}).click();await expect(dialog.getByText('Журнал скопирован.')).toBeVisible();const clipboard=await page.evaluate(()=>navigator.clipboard.readText());expect(clipboard).toContain('mls_failed');expect(clipboard).toContain('HTTP 429');for(const secret of ['TOKEN-SECRET','MLSPRIVATE','private.example','RAW-STATUS','RAW-ACCOUNT','fixture-me'])expect(clipboard).not.toContain(secret);
 const wait=page.waitForEvent('download');await dialog.getByRole('button',{name:'Экспорт TXT'}).click();const dl=await wait,txt=await readFile((await dl.path())!,'utf8');expect(txt.replace(/\r\n/g,'\n')).toBe(clipboard.replace(/\r\n/g,'\n'));for(const secret of ['TOKEN-SECRET','MLSPRIVATE','private.example','RAW-STATUS','RAW-ACCOUNT','fixture-me'])expect(txt).not.toContain(secret);expect(dl.suggestedFilename()).toBe('nexus-diagnostic-logs.txt');
 await dialog.getByRole('button',{name:'Очистить журнал'}).click();await expect(dialog.getByRole('group',{name:'Подтверждение очистки'})).toBeVisible();await dialog.getByRole('button',{name:'Отмена',exact:true}).click();expect(await page.evaluate(()=>(window as any).__diagnosticCalls.filter((x:string)=>x==='clear'))).toEqual([]);
 await dialog.getByRole('button',{name:'Очистить журнал'}).click();await dialog.getByRole('button',{name:'Подтвердить очистку'}).click();await expect(dialog.getByText('Локальный журнал очищен.')).toBeVisible();await expect(rows).toHaveCount(0);expect(await page.evaluate(()=>(window as any).__diagnosticCalls.filter((x:string)=>x==='clear'))).toEqual(['clear']);
 await dialog.getByRole('button',{name:'Закрыть диагностику'}).click();await expect(dialog).toHaveCount(0);await page.waitForTimeout(50);const count=await page.evaluate(()=>(window as any).__diagnosticCalls.length);await page.waitForTimeout(1250);expect(await page.evaluate(()=>(window as any).__diagnosticCalls.length)).toBe(count);
});
