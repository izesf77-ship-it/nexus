import {test as base,expect,type Page} from '@playwright/test';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`});await use(await context.newPage())}finally{await browser.close()}}});
test.beforeEach(async({isolatedPage:page})=>{
 await page.addInitScript(()=>{
  const calls:any[]=[];const pack={id:'builtin-emotions',title:'Эмоции',role:'builtin',revision:1,available:true,items:[{id:'builtin-emotions-01',emoji:'😀'}]};const book={packs:[pack],favorites:[] as any[],recent:[] as any[]};
  const text={id:'rich',chatId:'room',senderId:'peer',senderName:'Друг',mine:false,text:'**Жирный** _курсив_ ~~зачёркнутый~~ `код` [ссылка](https://example.com/a) [плохая](javascript:alert(1)) <img src=x onerror=alert(1)>',status:'sent',seq:1,createdAt:'2026-12-24T11:00:00Z'};
  const video={...text,id:'video',text:'',seq:2,media:{id:'video1',attachmentId:'video1',kind:'video_note',mime:'video/mp4',name:'circle.mp4',size:50,duration:12}};
  const photo={...text,id:'photo',text:'',seq:3,media:{id:'photo1',attachmentId:'photo1',kind:'photo',mime:'image/png',name:'fixture.png',size:80}};
  const sticker={...text,id:'sticker',text:'Пакетный стикер',seq:4,media:{id:'sticker1',attachmentId:'sticker1',kind:'sticker',mime:'image/png',name:'sticker.png',size:80},stickerPack:{id:'custom-fixture',title:'Набор fixture',revision:1,builtIn:false,available:true}};
  const png=Uint8Array.from(atob('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLttAAAAABJRU5ErkJggg=='),c=>c.charCodeAt(0));
  Object.defineProperty(window,'__packCalls',{get:()=>calls});
  Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user:{id:'me',username:'fixture',displayName:'Тест'}}),listChats:async()=>[{id:'room',title:'Тест стикеров',kind:'direct',unread:0,canSend:true},{id:'target',title:'Другой чат fixture',kind:'direct',unread:0,canSend:true}],messages:async(cid:string)=>cid==='room'?[text,video,photo,sticker]:[],markRead:async()=>true,signOut:async()=>{},getAppearance:async()=>({appearance:null}),listDevices:async()=>[],openMessageLink:async(url:string)=>{calls.push(['link',url]);return false},listStickers:async()=>[],listStickerPacks:async()=>book,getStickerPackItem:async()=>{throw Error('wrong item')},stickerPackAction:async(action:string,p:any)=>{calls.push([action,p]);if(action==='favorite')book.favorites=[p];if(action==='recent')book.recent=[p];return true},sendAttachment:async(chat:string,p:any)=>{calls.push(['send',chat,p.stickerSelection,p.mime,p.bytes.byteLength]);return {...text,id:'sent',mine:true,text:'',seq:3}},forwardMessage:async(p:any)=>{calls.push(['forward',p]);return {...sticker,id:'forwarded',chatId:p.targetChatId,mine:true,stickerPack:p.includeStickerPack?sticker.stickerPack:undefined}},downloadAttachment:async(cid:string,mid:string)=>{calls.push(['download',cid,mid]);if(mid==='photo')return {name:'fixture.png',mime:'image/png',bytes:png};throw Error('Тестовый отказ скачивания')},listSharedMedia:async(chat:string,p:any)=>{calls.push(['filter',p.filter]);return {items:p.filter==='overview'?[text,video,photo,{...text,id:'link-dup',text:'https://example.com/a'}]:p.filter==='links'?[text]:p.filter==='video_note'?[video]:p.filter==='photo'?[photo]:[],availableCount:1,nextBefore:null,hasMore:false}}}});
 });await page.goto('/');await page.getByRole('button',{name:'Открыть чат Тест стикеров'}).click();await expect(page.getByText('Жирный',{exact:true})).toBeVisible()
});
test('formatted text, explicit links, new local gallery categories and circle control',async({isolatedPage:page})=>{
 await expect(page.locator('.message-text strong')).toHaveText('Жирный');await expect(page.locator('.message-text em')).toHaveText('курсив');await expect(page.locator('.message-text s')).toHaveText('зачёркнутый');await expect(page.locator('.message-inline-code')).toHaveText('код');await expect(page.locator('.message-text img')).toHaveCount(0);
 await expect(page.getByRole('button',{name:'ссылка',exact:true})).toBeVisible();expect(await page.evaluate(()=>(window as any).__packCalls)).toEqual([]);
 await page.getByRole('button',{name:'ссылка',exact:true}).click();expect(await page.evaluate(()=>(window as any).__packCalls)).toEqual([['link','https://example.com/a']]);
 await expect(page.getByText(/javascript:alert/)).toBeVisible();await page.getByRole('button',{name:'Скорость видеокружка'}).click();await expect(page.getByRole('button',{name:'Скорость видеокружка'})).toHaveText('1.5×');await page.getByRole('button',{name:'Воспроизвести видеокружок'}).click();await expect(page.getByRole('alert')).toContainText('Тестовый отказ скачивания');
 await page.getByRole('button',{name:'Информация о чате'}).click();await page.getByRole('button',{name:'Медиа и файлы'}).click();const modal=page.getByRole('dialog',{name:'Медиа и файлы'});await modal.getByRole('button',{name:'Ссылки',exact:true}).click();await expect(modal.getByRole('button',{name:'ссылка',exact:true})).toBeVisible();await modal.getByRole('button',{name:'Кружки',exact:true}).click();await expect(modal.getByRole('button',{name:'Воспроизвести видеокружок'})).toBeVisible()
});
test('built-in pack selection, favorites and confirmation before actual send',async({isolatedPage:page})=>{
 await page.getByRole('button',{name:'Мои стикеры'}).click();const dialog=page.getByRole('dialog',{name:'Мои стикеры'});await dialog.getByRole('button',{name:'Эмоции',exact:true}).click();await dialog.getByRole('button',{name:'В избранные стикеры'}).click();await dialog.getByRole('button',{name:'Избранные',exact:true}).click();await expect(dialog.getByRole('button',{name:'Стикер 😀'})).toBeVisible();await dialog.getByRole('button',{name:'Стикер 😀'}).click();
 const draft=page.getByRole('dialog',{name:'Отправить вложение'});await expect(draft).toBeVisible();expect((await page.evaluate(()=>(window as any).__packCalls)).some((x:any)=>x[0]==='send')).toBe(false);await draft.getByRole('button',{name:'Отправить вложение'}).click();
 await expect(draft).toHaveCount(0);const sent=(await page.evaluate(()=>(window as any).__packCalls)).find((x:any)=>x[0]==='send');expect(sent.slice(0,4)).toEqual(['send','room',{packId:'builtin-emotions',stickerId:'builtin-emotions-01'},'image/png']);expect(sent[4]).toBeGreaterThan(0)
});

test('pack forwarding defaults to pixel-only, published capability requires own opt-in',async({isolatedPage:page})=>{
 const choose=async()=>{await page.getByText('Пакетный стикер',{exact:true}).click({button:'right'});await page.getByRole('button',{name:'Переслать',exact:true}).click();const modal=page.getByRole('dialog',{name:'Переслать сообщение'});await modal.getByRole('button',{name:/Другой чат fixture/}).click();return modal};
 let modal=await choose();const opt=modal.getByRole('checkbox',{name:/Переслать также набор/});await expect(opt).not.toBeChecked();await modal.getByRole('button',{name:'Переслать',exact:true}).click();await expect(modal).toHaveCount(0);
 modal=await choose();await modal.getByRole('checkbox',{name:/Переслать также набор/}).check();await modal.getByRole('button',{name:'Переслать',exact:true}).click();await expect(modal).toHaveCount(0);
 const forwards=(await page.evaluate(()=>(window as any).__packCalls)).filter((x:any)=>x[0]==='forward').map((x:any)=>x[1]);expect(forwards).toEqual([{sourceChatId:'room',targetChatId:'target',messageId:'sticker'},{sourceChatId:'room',targetChatId:'target',messageId:'sticker',includeStickerPack:true}]);
 modal=await choose();await expect(modal.getByRole('checkbox',{name:/Переслать также набор/})).not.toBeChecked()
});
test('iOS style gallery overview groups media, deduplicates links and loads full photo only on explicit click',async({isolatedPage:page})=>{
 await page.getByRole('button',{name:'Информация о чате'}).click();await page.getByRole('button',{name:'Медиа и файлы'}).click();const gallery=page.getByRole('dialog',{name:'Медиа и файлы'});
 await expect(gallery.getByRole('heading',{name:/Фото/})).toBeVisible();await expect(gallery.getByRole('heading',{name:/Ссылки/})).toBeVisible();await expect(gallery.getByRole('button',{name:'ссылка',exact:true})).toHaveCount(1);await expect(gallery.getByText('https://example.com/a',{exact:true})).toHaveCount(1);
 expect((await page.evaluate(()=>(window as any).__packCalls)).some((x:any)=>x[0]==='download')).toBe(false);
 await gallery.getByRole('button',{name:'Открыть фото fixture.png'}).click();const viewer=page.getByRole('dialog',{name:'Просмотр медиа'});await expect(viewer.getByRole('img',{name:'fixture.png'})).toBeVisible();await expect(viewer.getByRole('slider',{name:'Масштаб изображения'})).toBeVisible();expect((await page.evaluate(()=>(window as any).__packCalls)).filter((x:any)=>x[0]==='download')).toEqual([['download','room','photo']]);
 await viewer.getByRole('slider',{name:'Масштаб изображения'}).focus();await page.keyboard.press('End');await expect(viewer.getByRole('slider')).toHaveValue('3');await viewer.getByRole('button',{name:'Закрыть просмотр'}).click();await expect(viewer).toHaveCount(0);await expect(gallery.getByRole('button',{name:'Открыть фото fixture.png'})).toBeVisible()
});

test('public picker searches Russian captions, installs and sends one compatible image',async({isolatedPage:page})=>{
 await page.evaluate(()=>{
  const item={id:'nx-'+'a'.repeat(32),packId:'builtin-public-hello',width:1,height:1,format:'png',emoji:['👋'],keywords:['Привет!']};
  const pack={id:item.packId,version:1,title:'Приветствие',author:'Тест',category:'Общение',count:1,cover:item.id,stickers:[item]};
  const book={doc:{packs:[pack]},recent:[],prefs:{installed:[] as string[],order:[],favorites:[] as string[]}};
  (window as any).nexus.publicStickers=async(action:string,id:string)=>{
   if(action==='install')book.prefs.installed=[id];
   if(action==='favorite')book.prefs.favorites=[id];
   if(action==='preview'||action==='send')return Uint8Array.from(atob('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLttAAAAABJRU5ErkJggg=='),c=>c.charCodeAt(0));
   return structuredClone(book)
  };
 });
 await page.getByRole('button',{name:'Мои стикеры'}).click();
 const dlg=page.getByRole('dialog',{name:'Мои стикеры'});
 await expect(dlg.locator('.nx-create')).toBeVisible();
 await dlg.getByRole('button',{name:'Развернуть'}).click();
 await dlg.getByRole('button',{name:'Свернуть'}).click();
 await dlg.getByRole('button',{name:'Каталог'}).click();
 await dlg.getByText('Добавить',{exact:true}).click();
 await expect(dlg.getByText('Удалить',{exact:true})).toBeVisible();
 await dlg.locator('input[type=search]').fill('ПРИВЕТ');
 await dlg.locator('.nx-stamp').click({button:'right'});
 await dlg.getByText('В избранное',{exact:true}).click();
 await dlg.getByRole('button',{name:'Избранное',exact:true}).click();
 await dlg.locator('.nx-stamp').click();
 await expect.poll(()=>page.evaluate(()=>(window as any).__packCalls.filter((x:any)=>x[0]==='send'))).toEqual([
  ['send','room',{packId:'builtin-public-hello',stickerId:'nx-'+'a'.repeat(32)},'image/png',expect.any(Number)]
 ]);
});
