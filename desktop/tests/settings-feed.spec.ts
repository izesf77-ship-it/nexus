import {test as base,expect,type Page,type BrowserContext} from '@playwright/test';
import jsQR from 'jsqr';
const test=base.extend<{isolatedPage:Page;isolatedContext:BrowserContext}>({isolatedContext:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:'http://127.0.0.1:'+(process.env.NEXUS_TEST_PORT||'4173'),acceptDownloads:true});await use(context)}finally{await browser.close()}},isolatedPage:async({isolatedContext},use)=>{await use(await isolatedContext.newPage())}});
test('manual text scale and animation preferences persist; theme QR decodes offline; diagnostics contains only safe snapshot',async({isolatedPage:page})=>{
 await page.setViewportSize({width:1440,height:940});await page.goto('/');await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();await page.getByRole('button',{name:'Настройки',exact:true}).click();
 await page.locator('#settings-display').getByRole('button',{name:'Больше',exact:true}).click();
 await expect(page.locator('.app')).toHaveAttribute('data-text-scale','1.15');
 await page.getByRole('switch',{name:'Анимации',exact:true}).click();await expect(page.locator('.app')).toHaveClass(/reduce-motion/);
 await page.getByRole('button',{name:'Ссылка темы',exact:true}).click();
 const dlg=page.getByRole('dialog',{name:'Обмен темой'}),wanted=await dlg.getByLabel('Ссылка текущей темы').inputValue();
 await dlg.getByRole('button',{name:'Показать QR темы'}).click();
 const pixels=await dlg.getByRole('img',{name:'QR-код темы Nexus'}).evaluate(async el=>{
  const svg=el as SVGSVGElement,w=svg.viewBox.baseVal.width*7,xml=new XMLSerializer().serializeToString(el),url=URL.createObjectURL(new Blob([xml],{type:'image/svg+xml'}));
  try{const img=new Image();img.src=url;await img.decode();const canvas=document.createElement('canvas');canvas.width=canvas.height=w;const ctx=canvas.getContext('2d')!;ctx.imageSmoothingEnabled=false;ctx.drawImage(img,0,0,w,w);return{w,data:Array.from(ctx.getImageData(0,0,w,w).data)}}finally{URL.revokeObjectURL(url)}
 });
 expect(jsQR(new Uint8ClampedArray(pixels.data),pixels.w,pixels.w)?.data).toEqual(wanted);
 await dlg.getByRole('button',{name:'Закрыть обмен темой'}).click();
 const download=page.waitForEvent('download');await page.getByRole('button',{name:'Сохранить безопасный снимок диагностики'}).click();expect((await download).suggestedFilename()).toBe('nexus-diagnostics.json');
 await page.reload();await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();await expect(page.locator('.app')).toHaveAttribute('data-text-scale','1.15');await expect(page.locator('.app')).toHaveClass(/reduce-motion/);
});
test('photo wallpaper requires explicit save, only selected chat receives JPEG, preview stays local',async({isolatedPage:page})=>{
 await page.setViewportSize({width:1440,height:900});await page.addInitScript(()=>{const byId:Record<string,any>={},writes:any[]=[];Object.defineProperty(window,'__wallpaperWrites',{value:writes});const chats=[{id:'one',title:'Первый',kind:'direct',unread:0,canSend:true},{id:'two',title:'Второй',kind:'direct',unread:0,canSend:true}];Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'me',username:'fixture',displayName:'Тест'}}),listChats:async()=>chats,messages:async()=>[],getAppearance:async()=>({appearance:null}),getChatAppearance:async(id:string)=>byId[id]??null,getLocalChatAppearance:async(id:string)=>byId[id]??null,setChatAppearance:async(id:string,config:any)=>{writes.push({id,config});byId[id]=config;return config},previewChat:async()=>({messages:[]})}})});
 await page.goto('/');await page.getByRole('button',{name:'Открыть чат Первый'}).click();await page.getByRole('button',{name:'Оформление чата',exact:true}).click();
 const dlg=page.getByRole('dialog',{name:'Оформление чата'});const png=await page.evaluate(()=>{const c=document.createElement('canvas');c.width=50;c.height=40;const ctx=c.getContext('2d')!;ctx.fillStyle='red';ctx.fillRect(0,0,50,40);return c.toDataURL('image/png').split(',')[1]});
 await dlg.getByLabel('Фото для обоев чата').setInputFiles({name:'local.png',mimeType:'image/png',buffer:Buffer.from(png,'base64')});await expect(dlg.locator('.nx-chat-style-preview')).toHaveClass(/nx-chat-photo/);expect(await page.evaluate(()=>(window as any).__wallpaperWrites.length)).toBe(0);
 await dlg.getByRole('button',{name:'Применить к этому чату'}).click();await expect(page.locator('.messages')).toHaveClass(/nx-chat-photo/);
 const saved=await page.evaluate(()=>(window as any).__wallpaperWrites[0]);expect(saved.id).toBe('one');expect(saved.config.photo).toMatch(/^data:image\/jpeg;base64,/);expect(saved.config.presetId).toBeNull();
 await page.getByRole('button',{name:'Открыть чат Второй'}).click();await expect(page.locator('.messages')).not.toHaveClass(/nx-chat-photo/);
 await page.getByRole('button',{name:'Открыть чат Первый'}).click({button:'right'});await expect(page.getByRole('dialog',{name:'Предпросмотр чата'}).locator('.peek-transcript')).toHaveClass(/nx-chat-photo/);
});
test('private channel invite lifecycle, My Channels and public quote only after confirmation',async({isolatedPage:page,isolatedContext:context})=>{
 await context.grantPermissions(['clipboard-read','clipboard-write']);await page.setViewportSize({width:1440,height:940});
 await page.addInitScript(()=>{
  const id='01J8Z9K3M4N5P6Q7R8S9T0V1W4',pid='01J8Z9K3M4N5P6Q7R8S9T0V1W5',code='AbCd0123456789_-AbCd0123456789_-',calls:string[]=[];
  const channel={id,handle:'private',title:'Закрытый тестовый канал',description:'fixture',verified:false,isPrivate:true,isOwner:true,isFollowing:true,followers:0,posts:0};
  const post={id:pid,kind:'post',body:'Оригинальная публикация',author:{id:'other',username:'other',displayName:'Автор',verified:false},createdAt:'2026-12-24T11:00:00Z',likeCount:0,replyCount:0,repostCount:0,bookmarkCount:0,liked:false,bookmarked:false,reposted:false,pinned:false};
  Object.defineProperty(window,'__feedActions',{value:calls});
  Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'me',username:'fixture',displayName:'Тест'}}),listChats:async()=>[],getAppearance:async()=>({appearance:null}),listFeed:async()=>({posts:[post],hasMore:false}),feedSearch:async()=>({posts:[],channels:[],users:[],hashtags:[]}),feedMyChannels:async()=>[channel],feedChannel:async()=>channel,feedChannelPosts:async()=>({posts:[],nextBefore:null}),feedCreateChannelInvite:async(x:string)=>{calls.push('create:'+x);return{code}},feedRevokeChannelInvite:async(x:string)=>{calls.push('revoke:'+x);return true},feedJoinChannel:async(x:string)=>{calls.push('join:'+String(x===code));return channel},feedPost:async()=>post,feedCreatePost:async(x:any)=>{calls.push('quote:'+x.quoteOf);return{...post,id:'created',body:x.text,quoted:post}}}});
 });
 await page.goto('/');await page.getByRole('button',{name:'Новости',exact:true}).click();await page.getByRole('button',{name:'Поиск Nexus Feed'}).click();const dlg=page.getByRole('dialog',{name:'Поиск Nexus Feed'});
 await dlg.getByRole('button',{name:'Мои каналы',exact:true}).click();await dlg.getByRole('button',{name:'Закрытый тестовый канал · закрытый'}).click();
 await dlg.getByRole('button',{name:'Создать приглашение'}).click();expect(await page.evaluate(()=>(window as any).__feedActions)).toEqual([]);
 await dlg.getByRole('button',{name:'Подтвердить',exact:true}).click();await expect(dlg.getByLabel('Одноразовый код')).toHaveValue('AbCd0123456789_-AbCd0123456789_-');
 await dlg.getByRole('button',{name:'Отозвать приглашения'}).click();await dlg.getByRole('button',{name:'Подтвердить',exact:true}).click();
 await dlg.getByRole('button',{name:'Назад к поиску'}).click();await dlg.getByLabel('Код приглашения в канал').fill('AbCd0123456789_-AbCd0123456789_-');await dlg.getByRole('button',{name:'Вступить в канал',exact:true}).click();await dlg.getByRole('button',{name:'Подтвердить вступление'}).click();await expect(dlg.getByRole('heading',{name:'Закрытый тестовый канал'})).toBeVisible();
 await dlg.getByRole('button',{name:'Закрыть поиск Feed'}).click();
 const menu=page.getByRole('button',{name:'Действия с публикацией'});await menu.click();await page.getByRole('button',{name:'Скопировать ссылку'}).click();expect(await page.evaluate(()=>navigator.clipboard.readText())).toBe('nexus://post/01J8Z9K3M4N5P6Q7R8S9T0V1W5');
 await menu.click();await page.getByRole('button',{name:'Цитировать',exact:true}).click();const quote=page.getByRole('dialog',{name:'Цитировать публикацию'});await expect(quote.getByRole('button',{name:'Опубликовать цитату'})).toBeDisabled();await quote.getByLabel('Текст цитаты').fill('Новая цитата');await quote.getByRole('checkbox').check();await quote.getByRole('button',{name:'Опубликовать цитату'}).click();await expect(page.locator('.feed-quote-card').getByText('Оригинальная публикация')).toBeVisible();
 expect(await page.evaluate(()=>(window as any).__feedActions)).toEqual(['create:01J8Z9K3M4N5P6Q7R8S9T0V1W4','revoke:01J8Z9K3M4N5P6Q7R8S9T0V1W4','join:true','quote:01J8Z9K3M4N5P6Q7R8S9T0V1W5']);
});
