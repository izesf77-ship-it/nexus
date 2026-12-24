import {test as base,expect,type Page} from '@playwright/test';
import {mkdir} from 'node:fs/promises';

const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{
  const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;
  const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});
  try {const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`});await use(await context.newPage())}
  finally {await browser.close()}
}});

test('bundled Phosphor controls: genuine gear, fill state, and offline navigation',async({isolatedPage:page})=>{
  const external:string[]=[];
  const errors:string[]=[];
  page.on('request',r=>{if(!r.url().startsWith('http://127.0.0.1:')&&!/^(data:|blob:)/.test(r.url()))external.push(r.url())});
  page.on('pageerror',e=>errors.push(e.message));
  await page.setViewportSize({width:1440,height:940});
  await page.goto('/');
  await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();
  const rail=page.getByRole('navigation',{name:'Разделы'});
  const gear=rail.locator('[data-icon="settings"]');
  const chat=rail.locator('[data-icon="chat"]');
  await expect(gear).toHaveAttribute('data-icon-source','gear-bold');
  await expect(gear).toHaveAttribute('viewBox','0 0 256 256');
  await expect(chat).toHaveAttribute('data-icon-source','chats-fill');
  await expect(page.getByRole('button',{name:'Новый чат'}).locator('svg')).toHaveAttribute('data-icon-source','note-pencil-bold');
  await rail.getByRole('button',{name:'Настройки'}).click();
  await expect(gear).toHaveAttribute('data-icon-source','gear-fill');
  await expect(gear.locator('path')).toHaveAttribute('d',/^M216,130\.16/);
  await expect(chat).toHaveAttribute('data-icon-source','chats-bold');
  await expect(page.locator('[data-icon-unknown]')).toHaveCount(0);
  await mkdir('evidence',{recursive:true});
  await page.screenshot({path:'evidence/phosphor-settings-dark.png'});
  await page.getByRole('button',{name:'Сменить тему'}).click();
  await expect(page.locator('.theme-light')).toBeVisible();
  await expect(gear).toHaveAttribute('data-icon-source','gear-fill');
  await page.screenshot({path:'evidence/phosphor-settings-light.png'});
  await rail.getByRole('button',{name:'Профиль'}).click();
  await expect(rail.locator('[data-icon="profile"]')).toHaveAttribute('data-icon-source','user-circle-fill');
  await expect(gear).toHaveAttribute('data-icon-source','gear-bold');
  await expect(page.locator('[data-icon-unknown]')).toHaveCount(0);
  await rail.getByRole('button',{name:'Новости'}).click();
  await expect(rail.locator('[data-icon="feed"]')).toHaveAttribute('data-icon-source','newspaper-fill');
  await expect(page.locator('[data-icon-unknown]')).toHaveCount(0);
  expect(external).toEqual([]);
  expect(errors).toEqual([]);
});

test('verification glyph appears only for explicit verified status',async({isolatedPage:page})=>{
  await page.addInitScript(()=>{
    const user={id:'me',username:'fixture',displayName:'Fixture'};
    const official={id:'00000000000000000000000000',username:'nexus',displayName:'Official fixture',verified:true};
    const ordinary={id:'person',username:'person',displayName:'Ordinary fixture',verified:false};
    Object.defineProperty(window,'nexus',{value:{
      status:async()=>({authenticated:true,cryptoReady:true,user}),
      listChats:async()=>[
        {id:'official',kind:'official',title:official.displayName,peer:official,verified:true,canSend:false},
        {id:'ordinary',kind:'direct',title:ordinary.displayName,peer:ordinary,verified:false,canSend:true},
      ],
      messages:async()=>[],
      getUserProfile:async(id:string)=>id===official.id?official:ordinary,
      getAppearance:async()=>({appearance:null})
    }});
  });
  await page.goto('/');
  const official=page.getByRole('button',{name:'Открыть чат Official fixture'});
  const ordinary=page.getByRole('button',{name:'Открыть чат Ordinary fixture'});
  await expect(official).toBeVisible();
  const badge=official.getByLabel('Подтверждённый аккаунт');
  await expect(badge).toHaveCount(1);
  await expect(badge.locator('svg')).toHaveAttribute('data-icon-source','seal-check-fill');
  await expect(badge.locator('g[fill="#fff"] path')).toHaveCount(1);
  await expect(badge.locator('g[fill="currentColor"] path')).toHaveCount(1);
  await expect(ordinary.getByLabel('Подтверждённый аккаунт')).toHaveCount(0);
});
