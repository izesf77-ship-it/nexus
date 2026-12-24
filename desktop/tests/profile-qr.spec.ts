import {test as base,expect,type Page,type BrowserContext} from '@playwright/test';
const test=base.extend<{isolatedPage:Page;isolatedContext:BrowserContext}>({isolatedContext:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:'http://127.0.0.1:'+(process.env.NEXUS_TEST_PORT||'4173'),acceptDownloads:true});await use(context)}finally{await browser.close()}},isolatedPage:async({isolatedContext},use)=>{await use(await isolatedContext.newPage())}});
import jsQR from 'jsqr';
import {readFile,mkdir} from 'node:fs/promises';

test('profile QR uses exact public URL, decodes offline, saves PNG and closes by Escape',async({isolatedPage:page,isolatedContext:context})=>{
  const outside:string[]=[];
  page.on('request',r=>{if(!r.url().startsWith('http://127.0.0.1:')&&!r.url().startsWith('blob:')&&!r.url().startsWith('data:'))outside.push(r.url())});
  await context.grantPermissions(['clipboard-read','clipboard-write']);
  await page.addInitScript(()=>{
    const user={id:'fixtureUser',username:'fixture',displayName:'Кирилл · fixture'};
    Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user}),listChats:async()=>[],getProfile:async()=>user,getAppearance:async()=>({appearance:null})}})
  });
  await page.goto('/');
  await page.getByRole('button',{name:'Профиль',exact:true}).click();
  await page.getByRole('button',{name:'QR-код профиля',exact:true}).click();
  const dialog=page.getByRole('dialog',{name:'QR-код профиля'});
  await expect(dialog).toBeVisible();
  const expected='https://nexus.valhalla.zoomix-one.ru/u/fixture';
  await expect(dialog.getByLabel('Публичная ссылка профиля')).toHaveValue(expected);
  const pixels=await dialog.getByRole('img',{name:'Сканируемый QR-код ссылки Nexus'}).evaluate(async el=>{
    const xml=new XMLSerializer().serializeToString(el);
    const url=URL.createObjectURL(new Blob([xml],{type:'image/svg+xml'}));
    try {
      const img=new Image();img.src=url;await img.decode();
      const svg=el as SVGSVGElement,w=svg.viewBox.baseVal.width*10;
      const canvas=document.createElement('canvas');canvas.width=canvas.height=w;
      const ctx=canvas.getContext('2d')!;ctx.imageSmoothingEnabled=false;ctx.drawImage(img,0,0,w,w);
      return {data:Array.from(ctx.getImageData(0,0,w,w).data),w};
    }finally{URL.revokeObjectURL(url)}
  });
  const result=jsQR(new Uint8ClampedArray(pixels.data),pixels.w,pixels.w);
  expect(result?.data).toEqual(expected);
  await dialog.getByRole('button',{name:'Копировать',exact:true}).click();
  await expect(dialog.getByRole('status')).toHaveText('Ссылка скопирована');
  expect(await page.evaluate(()=>navigator.clipboard.readText())).toEqual(expected);
  const downloadWait=page.waitForEvent('download');
  await dialog.getByRole('button',{name:'Сохранить QR'}).click();
  const download=await downloadWait;
  expect(download.suggestedFilename()).toEqual('Nexus-fixture-QR.png');
  const bytes=await readFile((await download.path())!);
  expect(bytes.subarray(0,8).toString('hex')).toEqual('89504e470d0a1a0a');
  await mkdir('evidence',{recursive:true});await page.screenshot({path:'evidence/nexus-profile-qr.png'});
  await page.keyboard.press('Escape');
  await expect(dialog).toHaveCount(0);
  expect(outside).toEqual([]);
});
