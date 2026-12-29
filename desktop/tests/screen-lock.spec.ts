import {test,expect} from '@playwright/test';
test('protected startup never mounts the session until native unlock; relock hides login',async({page})=>{
 await page.addInitScript(()=>{
  let changed:(v:unknown)=>void;
  const state={enabled:true,locked:true,wait:0};
  Object.assign(window,{calls:0,relock:()=>changed({...state,locked:true}),nexus:{
   screenLock:async(action:string,pin:string)=>{
    if(action==='unlock'&&pin==='123456'){state.locked=false;changed({...state})}
    return {...state}
   },
   onScreenLock:(cb:typeof changed)=>{changed=cb;return ()=>{}},
   status:async()=>{(window as any).calls++;return {authenticated:false,cryptoReady:true}}
  }});
 });
 await page.goto('/');
 const title=page.getByRole('heading',{name:'Nexus заблокирован'});
 await expect(title).toBeVisible();
 const pin=page.getByLabel('PIN-код');
 await pin.fill('000000');await pin.press('Enter');
 await expect(page.getByRole('alert')).toContainText('Проверьте');
 expect(await page.evaluate(()=>(window as any).calls)).toBe(0);
 await pin.fill('123456');await pin.press('Enter');
 await expect(page.getByText('С возвращением')).toBeVisible();
 await page.evaluate(()=>(window as any).relock());
 await expect(title).toBeVisible();
 await expect(page.getByText('С возвращением')).toHaveCount(0);
});
