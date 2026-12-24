import {test as base,expect,type Page} from '@playwright/test';
import {mkdir} from 'node:fs/promises';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`,reducedMotion:'reduce'});await use(await context.newPage())}finally{await browser.close()}}});
async function openSettings(page:Page){
 await page.addInitScript(()=>{
  let enabled=true;const calls:string[]=[];Object.defineProperty(window,'__settingsCalls',{value:calls});
  const user={id:'fixture-account',displayName:'Тестовый профиль',username:'fixture',bio:'Тестовое описание'};
  Object.defineProperty(window,'nexus',{value:{
   status:async()=>({authenticated:true,cryptoReady:true,user}),
   getProfile:async()=>user,listChats:async()=>[],
   getEmailStatus:async()=>({email_masked:'f***@example.test',verified:true}),
   getRestrictions:async()=>({level:'none',limits:{messages_per_minute:100,new_chats_per_day:20,contacts_per_day:20,reports_per_day:10},appealable:false}),
   listDevices:async()=>[{id:'fixture-pc',name:'Тестовый ПК',platform:'windows',current:true,revoked:false,trusted:true}],
   recoveryStatus:async()=>({scheme:'hkdf-v1',hasEscrow:true,pendingRotation:false}),
   getNotificationSettings:async()=>({enabled}),
   setNotificationSettings:async({enabled:value}:{enabled:boolean})=>{enabled=value;calls.push('notification:'+String(value));return {enabled}},
   getCacheInfo:async()=>({bytes:1024,messageCount:1,clearable:true}),
  }});
 });
 await page.goto('/');await page.getByRole('button',{name:'Настройки',exact:true}).click();
 await expect(page.getByRole('heading',{name:'Настройки',exact:true})).toBeVisible();
 await expect(page.locator('.rail-btn.active')).toHaveCount(1);await expect(page.locator('.rail-btn.active')).toHaveText('Настройки');
 await expect(page.getByRole('switch',{name:'Уведомления Windows'})).toHaveAttribute('aria-checked','true');
}
test('iOS-style desktop settings: real sections, colored tiles, working shortcuts and notifications',async({isolatedPage:page})=>{
 const failures:string[]=[];const outside:string[]=[];page.on('pageerror',e=>failures.push(e.message));page.on('request',r=>{if(!r.url().startsWith(`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`)&&!r.url().startsWith('data:'))outside.push(r.url())});
 await page.setViewportSize({width:1440,height:940});await openSettings(page);
 const index=page.locator('.settings-index');const account=index.getByRole('region',{name:'Аккаунт'});
 await expect(account.locator('.tone-blue [data-icon="profile"]')).toBeVisible();
 await expect(account.locator('.tone-cyan [data-icon="mail"]')).toBeVisible();
 await expect(account.locator('.tone-orange [data-icon="shieldhalf"]')).toBeVisible();
 await expect(index.locator('.tone-purple [data-icon="palette"]')).toBeVisible();
 await expect(index.locator('.tone-cyan [data-icon="images"]')).toBeVisible();
 await expect(index.locator('.tone-coral [data-icon="bellring"]')).toBeVisible();
 await mkdir('evidence',{recursive:true});await page.screenshot({path:'evidence/nexus-settings-dark.png'});
 await index.getByRole('button',{name:/Email/}).click();await expect(page.locator('#settings-email h2')).toBeFocused();
 await expect(page.getByText('f***@example.test',{exact:true})).toBeVisible();
 await index.getByRole('button',{name:/Ограничения/}).click();await expect(page.locator('#settings-restrictions h2')).toBeFocused();
 await index.getByRole('button',{name:/Темы и оформление/}).click();await expect(page.locator('#settings-themes h2')).toBeFocused();
 await index.getByRole('button',{name:/Фон чатов/}).click();await expect(page.locator('#settings-wallpapers')).toBeFocused();
 await page.getByRole('switch',{name:'Уведомления Windows'}).click();await expect(page.getByRole('switch',{name:'Уведомления Windows'})).toHaveAttribute('aria-checked','false');
 expect(await page.evaluate(()=> (window as any).__settingsCalls)).toEqual(['notification:false']);
 await index.getByRole('button',{name:/Акцентный цвет/}).click();await expect(page.locator('#settings-accent h2')).toBeFocused();
 await index.getByRole('button',{name:/Локальный кэш/}).click();await expect(page.locator('#settings-cache h2')).toBeFocused();
 await page.getByRole('button',{name:'Сменить тему'}).click();await expect(page.locator('.theme-light')).toBeVisible();await page.locator('.settings-hub-page').evaluate(e=>e.scrollTop=0);await page.screenshot({path:'evidence/nexus-settings-light.png'});
 await index.getByRole('button',{name:/Профиль/}).click();await expect(page.getByRole('heading',{name:'Тестовый профиль'})).toBeVisible();
 expect(failures).toEqual([]);expect(outside).toEqual([]);
});
test('settings groups adapt to compact window without overflow',async({isolatedPage:page})=>{
 await page.setViewportSize({width:430,height:920});await openSettings(page);
 const index=page.locator('.settings-index');
 const columns=await index.evaluate(e=>getComputedStyle(e).gridTemplateColumns.split(' ').length);expect(columns).toBe(1);
 const width=await page.locator('.settings-hub-inner').evaluate(e=>({scroll:e.scrollWidth,client:e.clientWidth}));expect(width.scroll).toBeLessThanOrEqual(width.client+1);
 await page.screenshot({path:'evidence/nexus-settings-430.png'});
 await index.getByRole('button',{name:/Темы и оформление/}).click();await expect(page.locator('#settings-themes h2')).toBeFocused();
});
