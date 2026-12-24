import {test as base,expect,type Page} from '@playwright/test';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`});await use(await context.newPage())}finally{await browser.close()}}});

// Valid PCM silence for transport/player assertions. No microphone or real user data.
test.beforeEach(async({isolatedPage:page})=>{
 await page.addInitScript(()=>{
  const calls:string[]=[];let user={id:'me',username:'fixture',displayName:'Тест'};
  const waveform=Array.from({length:48},(_,i)=>10+i%10*9);
  const items=['a','b','broken'].map((id,i)=>({id,chatId:'room',senderId:i===1?'me':'peer',senderName:i===1?'Тест':'Друг',mine:i===1,text:'',status:'sent',seq:i+1,createdAt:'2026-12-24T11:00:00Z',media:{id:'media-'+id,attachmentId:'attachment-'+id,kind:'voice',mime:'audio/wav',name:'voice.wav',size:320044,duration:20,waveform}}));
  Object.defineProperty(window,'__voiceCalls',{get:()=>calls});
  Object.defineProperty(window,'nexus',{value:{status:async()=>({authenticated:true,cryptoReady:true,user}),listChats:async()=>[{id:'room',title:'Голосовые тесты',kind:'direct',unread:0,canSend:true}],messages:async()=>items,markRead:async()=>true,signOut:async()=>{},getAppearance:async()=>({appearance:null}),listDevices:async()=>[],requestMicrophone:async()=>false,requestVideoNote:async()=>false,downloadAttachment:async(chat:string,id:string)=>{
   if(chat!=='room')throw Error('wrong chat');calls.push(id);
   if(id==='broken')throw Error('Проверка вложения не пройдена');
   const bytes=new Uint8Array(44+8000*20*2),view=new DataView(bytes.buffer);
   const ascii=(offset:number,s:string)=>{for(let i=0;i<s.length;i++)view.setUint8(offset+i,s.charCodeAt(i))};
   ascii(0,'RIFF');view.setUint32(4,bytes.length-8,true);ascii(8,'WAVE');ascii(12,'fmt ');view.setUint32(16,16,true);view.setUint16(20,1,true);view.setUint16(22,1,true);view.setUint32(24,8000,true);view.setUint32(28,16000,true);view.setUint16(32,2,true);view.setUint16(34,16,true);ascii(36,'data');view.setUint32(40,bytes.length-44,true);
   return {name:'voice.wav',mime:'audio/wav',bytes};
  }}});
 });await page.goto('/');await page.getByRole('button',{name:'Открыть чат Голосовые тесты'}).click();await expect(page.locator('.nx-voice-card')).toHaveCount(3);
});
test('voice waveform, confirmed local download, exclusive audio, seek and iOS speed cycle',async({isolatedPage:page})=>{
 const cards=page.locator('.nx-voice-card'),a=cards.nth(0),b=cards.nth(1);
 expect(await page.evaluate(()=>(window as any).__voiceCalls)).toEqual([]);
 await expect(a.locator('.nx-voice-bars i')).toHaveCount(28);
 await expect(a.getByRole('slider')).toBeDisabled();
 await a.getByRole('button',{name:'Воспроизвести голосовое сообщение'}).click();await expect(a.getByRole('button',{name:'Пауза голосового сообщения'})).toBeVisible();
 await expect.poll(()=>a.locator('audio').evaluate((e:any)=>e.duration)).toBe(20);
 await expect(a.getByRole('slider')).toBeEnabled();
 await a.getByRole('button',{name:'Скорость воспроизведения 1×'}).click();await expect(a.getByRole('button',{name:'Скорость воспроизведения 1,5×'})).toBeVisible();expect(await a.locator('audio').evaluate((e:any)=>e.playbackRate)).toBe(1.5);
 await a.getByRole('button',{name:'Скорость воспроизведения 1,5×'}).click();expect(await a.locator('audio').evaluate((e:any)=>e.playbackRate)).toBe(2);
 await a.getByRole('button',{name:'Пауза голосового сообщения'}).click();
 const slider=a.getByRole('slider');await slider.fill('500');await expect.poll(()=>a.locator('audio').evaluate((e:any)=>e.currentTime)).toBeCloseTo(10,1);
 await b.getByRole('button',{name:'Воспроизвести голосовое сообщение'}).click();await expect(b.getByRole('button',{name:'Пауза голосового сообщения'})).toBeVisible();await expect(a.getByRole('button',{name:'Воспроизвести голосовое сообщение'})).toBeVisible();expect(await a.locator('audio').evaluate((e:any)=>e.paused)).toBe(true);expect(await b.locator('audio').evaluate((e:any)=>e.playbackRate)).toBe(2);
 await b.getByRole('button',{name:'Скорость воспроизведения 2×'}).click();expect(await b.locator('audio').evaluate((e:any)=>e.playbackRate)).toBe(1);
 expect(await page.evaluate(()=>(window as any).__voiceCalls)).toEqual(['a','b']);
 await page.screenshot({path:'evidence/nexus-voice.png'});
});
test('failed voice download does not play or expose export, and can retry',async({isolatedPage:page})=>{
 const broken=page.locator('.nx-voice-card').nth(2);
 await broken.getByRole('button',{name:'Воспроизвести голосовое сообщение'}).click();await expect(broken.getByRole('alert')).toHaveText('Проверка вложения не пройдена');await expect(broken.getByRole('button',{name:'Сохранить вложение'})).toHaveCount(0);await expect(broken.getByRole('slider')).toBeDisabled();expect(await broken.locator('audio').evaluate((e:any)=>e.paused)).toBe(true);
 await broken.getByRole('button',{name:'Воспроизвести голосовое сообщение'}).click();await expect.poll(()=>page.evaluate(()=>(window as any).__voiceCalls)).toEqual(['broken','broken']);
});
test('video-note recorder advertises original 60-second limit and respects denied permission',async({isolatedPage:page})=>{
 await page.getByRole('button',{name:'Записать видеокружок'}).click();const dialog=page.getByRole('dialog',{name:'Видеосообщение'});await expect(dialog.getByText('0 с / 60 с')).toBeVisible();await dialog.getByRole('button',{name:'Начать запись видео'}).click();await expect(dialog.getByRole('alert')).toBeVisible();await dialog.getByRole('button',{name:'Отмена видео'}).click();await expect(dialog).toHaveCount(0);
});
