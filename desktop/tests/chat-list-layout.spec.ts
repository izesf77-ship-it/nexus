import {test as base,expect,type Page} from '@playwright/test';
import {mkdir} from 'node:fs/promises';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{const bin=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;const browser=await playwright.chromium.launch(bin?{executablePath:bin,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});try{const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`});await use(await context.newPage())}finally{await browser.close()}}});
const separator=(page:Page)=>page.getByRole('separator',{name:'Ширина списка чатов'});
const chat=(page:Page,name:string)=>page.getByRole('button',{name:`Открыть чат ${name}`});
const pane=(page:Page)=>page.locator('#chat-list-pane');
async function openDemo(page:Page){await page.goto('/');await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();await expect(page.getByRole('heading',{name:'Nexus Team'})).toBeVisible()}
async function width(page:Page){return Math.round((await pane(page).boundingBox())!.width)}
async function drag(page:Page,delta:number){
 const r=(await separator(page).boundingBox())!;const x=r.x+r.width/2,y=r.y+r.height/2;
 await page.mouse.move(x,y);await page.mouse.down();await page.mouse.move(x+delta,y,{steps:10});await page.mouse.up();
}
test('desktop separator genuinely resizes, collapses to avatars and restores across reload',async({isolatedPage:page})=>{
 const errors:string[]=[];page.on('pageerror',e=>errors.push(e.message));
 await page.setViewportSize({width:1440,height:940});await openDemo(page);
 const baseline=await width(page);expect(baseline).toBe(340);
 await drag(page,105);expect(await width(page)).toBe(445);
 await drag(page,-360);await expect(page.locator('.workspace')).toHaveClass(/compact-chats/);expect(await width(page)).toBe(82);
 await expect(pane(page).locator('.list-body').first()).toBeHidden();
 await expect(chat(page,'Анна Волкова').locator('.avatar')).toBeVisible();
 await expect(chat(page,'Анна Волкова').locator('.compact-unread')).toHaveText('1');
 await expect(chat(page,'Nexus Team')).toHaveAttribute('aria-current','true');
 await expect(chat(page,'Анна Волкова')).toHaveAttribute('title',/Анна Волкова/);
 await chat(page,'Анна Волкова').click({button:'right'});
 await expect(page.getByRole('dialog',{name:'Предпросмотр чата'})).toBeVisible();
 await page.keyboard.press('Escape');
 await expect(chat(page,'Анна Волкова').locator('.compact-unread')).toHaveText('1');
 await chat(page,'Анна Волкова').click();
 await expect(page.getByRole('heading',{name:'Анна Волкова'})).toBeVisible();
 await expect(chat(page,'Анна Волкова')).toHaveAttribute('aria-current','true');
 await expect(chat(page,'Анна Волкова').locator('.compact-unread')).toHaveCount(0);
 await mkdir('evidence',{recursive:true});await page.screenshot({path:'evidence/nexus-compact-chats-dark.png'});
 await page.getByRole('button',{name:'Сменить тему'}).click();await page.screenshot({path:'evidence/nexus-compact-chats-light.png'});
 await openDemo(page);expect(await width(page)).toBe(82);
 await page.getByRole('button',{name:'Развернуть список чатов'}).click();expect(await width(page)).toBe(445);
 await page.getByRole('button',{name:'Свернуть список чатов'}).click();expect(await width(page)).toBe(82);
 await drag(page,280);expect(await width(page)).toBe(362);
 await separator(page).dblclick();expect(await width(page)).toBe(82);
 await separator(page).dblclick();expect(await width(page)).toBe(362);
 expect(errors).toEqual([]);
});
test('keyboard and search remain accessible in avatars-only mode; compact choice persists across viewport changes',async({isolatedPage:page})=>{
 await page.setViewportSize({width:1280,height:820});await openDemo(page);
 await separator(page).focus();await separator(page).press('ArrowLeft');expect(await width(page)).toBe(316);
 await separator(page).press('End');expect(await width(page)).toBe(520);
 await separator(page).press('Home');expect(await width(page)).toBe(82);
 await expect(separator(page)).toHaveAttribute('aria-valuetext','Только аватарки');
 await page.keyboard.press('Control+k');await expect(page.getByRole('textbox',{name:'Поиск по чатам'})).toBeFocused();
 expect(await width(page)).toBe(520);
 await page.getByRole('textbox',{name:'Поиск по чатам'}).fill('Мария');
 await separator(page).press('Home');await expect(chat(page,'Мария')).toBeVisible();await expect(chat(page,'Анна Волкова')).toHaveCount(0);
 await page.getByRole('button',{name:'Поиск и фильтры чатов'}).click();
 await expect(page.getByRole('textbox',{name:'Поиск по чатам'})).toBeFocused();
 await expect(page.getByRole('textbox',{name:'Поиск по чатам'})).toHaveValue('Мария');
 await page.getByRole('button',{name:'Очистить поиск'}).click();
 await separator(page).press('Home');
 await page.setViewportSize({width:390,height:844});
 await expect(separator(page)).toBeHidden();
 await page.getByRole('button',{name:'Назад к чатам'}).click();
 await expect(pane(page).locator('.list-body').first()).toBeVisible();
 await chat(page,'Анна Волкова').click();await expect(page.getByRole('heading',{name:'Анна Волкова'})).toBeVisible();
 await page.setViewportSize({width:1280,height:820});await expect.poll(()=>width(page)).toBe(82);
 await separator(page).press('ArrowRight');expect(await width(page)).toBe(520);
});
test('desktop resizing clamps to remaining space with info panel and on a smaller window',async({isolatedPage:page})=>{
 await page.setViewportSize({width:1280,height:820});await openDemo(page);
 await separator(page).press('End');expect(await width(page)).toBe(520);
 await page.getByRole('button',{name:'Информация о чате'}).click();
 expect(await width(page)).toBe(520); // 1280-80-260-330 = 610
 await page.setViewportSize({width:1024,height:740});await expect.poll(()=>width(page)).toBe(432);
 await expect(separator(page)).toHaveAttribute('aria-valuemax','432');
 await page.setViewportSize({width:760,height:600});await expect.poll(()=>width(page)).toBe(394);
 await separator(page).press('Home');expect(await width(page)).toBe(82);
 await separator(page).press('Enter');expect(await width(page)).toBe(394);
 await page.getByRole('button',{name:'Закрыть сведения'}).click();
 await expect(page.locator('.details')).toHaveCount(0);
 expect(await width(page)).toBe(394);
 await expect(page.locator('.content')).toBeVisible();
 expect(await page.locator('.workspace').evaluate(e=>e.scrollWidth<=e.clientWidth)).toBe(true);
});
