import {test as base,expect,type Page,type BrowserContext} from '@playwright/test';
import {readFile} from 'node:fs/promises';
const test=base.extend<{isolatedPage:Page;isolatedContext:BrowserContext}>({isolatedContext:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:'http://127.0.0.1:'+(process.env.NEXUS_TEST_PORT||'4173'),acceptDownloads:true});await use(context)}finally{await browser.close()}},isolatedPage:async({isolatedContext},use)=>{await use(await isolatedContext.newPage())}});
test('incoming OS post link prompts before server retrieval, rejects mismatched identity and opens real Feed read only',async({isolatedPage:page})=>{
 await page.setViewportSize({width:1280,height:850});await page.addInitScript(()=>{
  const id='01J8Z9K3M4N5P6Q7R8S9T0V1W5',requests:string[]=[],queue:any[]=['https://bad',id,id];let available=false,wrong=true;
  const post={id,kind:'post',body:'Действительная публикация',author:{id:'other',username:'other',displayName:'Автор',verified:false},createdAt:'2026-12-24T11:00:00Z',likeCount:0,replyCount:0,repostCount:0,bookmarkCount:0,liked:false,bookmarked:false,reposted:false,pinned:false};
  Object.defineProperty(window,'__postRequests',{value:requests});Object.defineProperty(window,'__enablePostQueue',{value:()=>{available=true}});Object.defineProperty(window,'__rightPost',{value:()=>{wrong=false}});
  Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'me',username:'fixture',displayName:'Тест'}}),listChats:async()=>[],getAppearance:async()=>({appearance:null}),takePostLink:async()=>available?queue.shift()??null:null,feedPost:async(x:string)=>{requests.push(x);return wrong?{...post,id:'unrelated'}:post}}});
 });
 await page.goto('/');await page.evaluate(()=>(window as any).__enablePostQueue());
 const dlg=page.getByRole('dialog',{name:'Публикация по ссылке'});await expect(dlg).toBeVisible({timeout:8000});
 expect(await page.evaluate(()=>(window as any).__postRequests)).toEqual([]);
 await dlg.getByRole('button',{name:'Открыть публикацию'}).click();await expect(dlg.getByRole('alert')).toBeVisible();await expect(dlg.getByText('Действительная публикация')).toHaveCount(0);
 await page.evaluate(()=>(window as any).__rightPost());await dlg.getByRole('button',{name:'Открыть публикацию'}).click();await expect(dlg.getByText('Действительная публикация')).toBeVisible();
 expect(await page.evaluate(()=>(window as any).__postRequests)).toEqual(['01J8Z9K3M4N5P6Q7R8S9T0V1W5','01J8Z9K3M4N5P6Q7R8S9T0V1W5']);
 await dlg.getByRole('button',{name:'Закрыть публикацию по ссылке'}).click();
 await expect(dlg).toBeVisible({timeout:8000});await dlg.getByRole('button',{name:'Закрыть публикацию по ссылке'}).click();expect(await page.evaluate(()=>(window as any).__postRequests.length)).toBe(2);
});
test('theme photo QR import decodes the saved PNG offline and previews without applying; invalid photo rejected',async({isolatedPage:page})=>{
 const requests:string[]=[];page.on('request',r=>{if(!r.url().startsWith('http://127.0.0.1:')&&!r.url().startsWith('data:')&&!r.url().startsWith('blob:'))requests.push(r.url())});
 await page.setViewportSize({width:1440,height:940});await page.goto('/');await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();await page.getByRole('button',{name:'Настройки',exact:true}).click();
 await page.getByRole('button',{name:'Ссылка темы',exact:true}).click();const modal=page.getByRole('dialog',{name:'Обмен темой'}),wanted=await modal.getByLabel('Ссылка текущей темы').inputValue();
 await modal.getByRole('button',{name:'Показать QR темы'}).click();const downloaded=page.waitForEvent('download');await modal.getByRole('button',{name:'Сохранить QR темы (PNG)'}).click();const dl=await downloaded;
 const initial=await page.evaluate(()=>localStorage.getItem('nexus-custom-themes'));
 await modal.getByLabel('Фото QR-кода темы').setInputFiles({name:'theme-qr.png',mimeType:'image/png',buffer:await readFile((await dl.path())!)});
 await expect(modal.getByLabel('Ссылка для импорта')).toHaveValue(wanted);await expect(modal.getByRole('button',{name:'Установить тему'})).toBeVisible();
 expect(await page.evaluate(()=>localStorage.getItem('nexus-custom-themes'))).toEqual(initial);
 await modal.getByRole('button',{name:'Закрыть обмен темой'}).click();await page.getByRole('button',{name:'Ссылка темы',exact:true}).click();
 await modal.getByLabel('Фото QR-кода темы').setInputFiles({name:'invalid.png',mimeType:'image/png',buffer:Buffer.from('bad')});await expect(modal.getByText('Неверное или слишком большое изображение.')).toBeVisible();await expect(modal.getByRole('button',{name:'Установить тему'})).toHaveCount(0);expect(requests).toEqual([]);
});
test('diagnostics native snapshot displays and downloads only allowed facts, not raw fixture secret fields',async({isolatedPage:page})=>{
 await page.setViewportSize({width:1280,height:850});await page.addInitScript(()=>{Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'me',username:'fixture',displayName:'Тест'}}),listChats:async()=>[],getAppearance:async()=>({appearance:null}),getDiagnosticsSnapshot:async()=>({schema:2,client:'Nexus Desktop',version:'0.13.0',packaged:true,platform:'win32',architecture:'x64',runtime:{electron:'45.8.2',chromium:'161.0.0',node:'24.0.0',secret:'TOKEN-SECRET'},secureStorage:true,sidecarPresent:true,protocolRegistered:true,privateToken:'TOKEN-SECRET',path:'PRIVATE-PATH'})}})});
 await page.goto('/');await page.getByRole('button',{name:'Настройки',exact:true}).click();const diag=page.locator('#settings-diagnostics');await expect(diag.getByText('Electron 45.8.2')).toBeVisible();await expect(diag.getByText('TOKEN-SECRET')).toHaveCount(0);
 const wait=page.waitForEvent('download');await diag.getByRole('button',{name:'Сохранить безопасный снимок диагностики'}).click();const d=await wait,raw=await readFile(await d.path()!,'utf8');expect(raw).not.toContain('TOKEN-SECRET');expect(raw).not.toContain('PRIVATE-PATH');const j=JSON.parse(raw);expect(j.native.version).toBe('0.13.0');expect(j.native.secureStorage).toBe(true);
 await page.locator('.settings-index').getByRole('button',{name:/Поддержка/}).click();await expect(page.locator('#settings-support h2')).toBeFocused();await expect(page.getByLabel('Адрес поддержки Nexus')).toHaveValue('support@zoomix-one.ru');
 await page.locator('.settings-index').getByRole('button',{name:/Конфиденциальность/}).click();await expect(page.locator('#settings-privacy h2')).toBeFocused();
});
