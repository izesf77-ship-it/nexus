import {test as base,expect,type Page} from '@playwright/test';
const test=base.extend<{isolatedPage:Page}>({isolatedPage:async({playwright},use)=>{
 const binary=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;
 const browser=await playwright.chromium.launch(binary?{executablePath:binary,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{headless:true});
 try {
  const context=await browser.newContext({baseURL:`http://127.0.0.1:${process.env.NEXUS_TEST_PORT||'4173'}`,reducedMotion:'reduce'});
  await use(await context.newPage());
 } finally {await browser.close()}
}});
test('seasonal artwork is bundled, accessible and disabled by ordinary theme or changed wallpaper',async({isolatedPage:page})=>{
 const requests:string[]=[];const failures:string[]=[];
 page.on('request',r=>requests.push(r.url()));page.on('pageerror',e=>failures.push(e.message));
 await page.setViewportSize({width:1440,height:940});
 await page.goto('/');await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();
 const messages=page.locator('.messages'),brand=page.locator('.window-brand');
 const background=()=>messages.evaluate(e=>getComputedStyle(e).backgroundImage);
 const ornament=()=>brand.evaluate(e=>getComputedStyle(e,'::after').backgroundImage);
 await expect.poll(background).toMatch(/winter-night-[^"]+\.svg/);
 expect(await brand.evaluate(e=>getComputedStyle(e,'::after').animationName)).toBe('none');
 expect(await ornament()).toContain('data:image/svg+xml');
 await page.getByRole('button',{name:'Сменить тему'}).click();
 await expect.poll(background).toMatch(/winter-day-[^"]+\.svg/);
 const contrast=await page.evaluate(()=>{
  const canvas=document.createElement('canvas');canvas.width=1;canvas.height=1;
  const ctx=canvas.getContext('2d')!;
  const lum=(color:string)=>{ctx.clearRect(0,0,1,1);ctx.fillStyle=color;ctx.fillRect(0,0,1,1);const p=ctx.getImageData(0,0,1,1).data;return [.2126,.7152,.0722].reduce((sum,k,i)=>{const a=p[i]/255;return sum+k*(a<=.04045?a/12.92:((a+.055)/1.055)**2.4)},0)};
  return Array.from(document.querySelectorAll('.list-actions .icon-btn,.chat-actions .icon-btn,.composer-tools .icon-btn,.composer-input .icon-btn')).filter(el=>!el.hasAttribute('disabled')).map(el=>{const style=getComputedStyle(el),parent=getComputedStyle(el.parentElement!);const bg=style.backgroundColor==='rgba(0, 0, 0, 0)'?parent.backgroundColor:style.backgroundColor;const l=lum(style.color),r=lum(bg);return {icon:el.getAttribute('aria-label'),ratio:(Math.max(l,r)+.05)/(Math.min(l,r)+.05)}})
 });
 for(const value of contrast)expect(value.ratio,value.icon||'icon').toBeGreaterThanOrEqual(4.5);

 await page.getByRole('button',{name:'Настройки',exact:true}).click();
 await page.getByRole('button',{name:'Обои Небо'}).click();
 await page.getByRole('button',{name:'Чаты',exact:true}).click();
 expect(await background()).not.toContain('winter-day');
 await page.getByRole('button',{name:'Настройки',exact:true}).click();
 await page.getByRole('button',{name:'Применить тему Новогодняя сказка'}).click();
 await page.getByRole('button',{name:'Применить тему Nexus Desktop'}).click();
 await page.getByRole('button',{name:'Чаты',exact:true}).click();
 expect(await background()).not.toContain('winter-');
 expect(await ornament()).not.toContain('data:image/svg+xml');
 expect(failures).toEqual([]);
 expect(requests.filter(u=>!u.startsWith('http://127.0.0.1:')&&!/^(data:|blob:)/.test(u))).toEqual([]);
});
