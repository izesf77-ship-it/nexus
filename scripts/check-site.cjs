// Run against a full staged site, with Playwright available on NODE_PATH.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const {createHash} = require('node:crypto');
const base = new URL(process.argv[2] || 'http://127.0.0.1:8000/');
assert(['localhost','127.0.0.1'].includes(base.hostname), 'Use a local test server');
(async () => {
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM || undefined});
  const errors = [];
  try {
    for (const width of [1440,1024,768,390,320]) {
      const page = await browser.newPage({viewport:{width,height:900},reducedMotion:'reduce',colorScheme:'light'});
      page.setDefaultTimeout(5000);
      const get = selector => page.locator(selector);
      page.on('pageerror', e => errors.push(e.message));
      page.on('request', r => {if (new URL(r.url()).origin !== base.origin) errors.push(r.url())});
      await page.goto(base.href);
      await page.waitForSelector('.distribution details', {state:'attached'});
      assert.equal(await get('.distribution details').count(),3);
      await get('.theme').click();
      await page.reload();
      assert.equal(await get('html').getAttribute('data-theme'),'dark');
      if (width <= 900) {
        await get('.menu').click();
        await get('#nav.open a[href="#faq"]').click();
        assert.equal(await get('.menu').getAttribute('aria-expanded'),'false');
        await page.evaluate(()=>window.scrollTo(0,0));
      }
      for (const scene of ['1','0']) {
        await get('[data-dir="1"]').click();
        assert.equal(await get('.hero').getAttribute('data-scene'),scene);
        assert.equal(await get('[data-go="'+scene+'"]').getAttribute('aria-pressed'),'true');
        assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width);
        assert.ok(await page.evaluate(()=>document.querySelector('.hero-buttons').getBoundingClientRect().right <= innerWidth));
      }
      await get('[data-qr]').click();
      assert.ok(await get('dialog[open] .modal-art svg').isVisible());
      await page.keyboard.press('Escape');
      for (const key of ['chat','calls','emoji','devices']) {
        await get('[data-detail="'+key+'"]').click();
        await get('dialog[open] .modal-actions button').click();
        assert.equal(await get('dialog[open]').count(),0);
        if (key === 'chat' || key === 'calls') {
          assert.equal(await get('.hero').getAttribute('data-scene'), key === 'chat' ? '0' : '1');
          assert.ok(await get('#screens').evaluate(el=>el === document.activeElement));
        } else {
          assert.ok(await get(key === 'devices' ? '#download' : '[data-detail="emoji"]').evaluate(el=>el === document.activeElement));
        }
      }
      assert.equal(await get('[data-go]').count(),2);
      assert.equal(await get('#tour, #viewer, .stickers').count(),0);
      assert.deepEqual(await page.evaluate(()=>Array.from(document.querySelectorAll('a[href^="#"]'))
        .filter(a=>!document.getElementById(a.hash.slice(1))).map(a=>a.hash)),[]);
      const message = get('.safe-bubble span');
      const original = await message.innerText();
      const requests = [];
      const record = r => requests.push(r.url());
      await get('#security').scrollIntoViewIfNeeded();
      await get('.safe-lock').evaluate(img=>img.decode());
      page.on('request',record);
      await get('.next-step').click();
      await page.waitForFunction(()=>document.querySelector('.safe-bubble span').textContent.length > 1);
      const encrypted = await message.innerText();
      assert.match(encrypted,/^[A-Za-z0-9+/]{16}…$/);
      await get('.next-step').click();
      await page.waitForFunction(text=>document.querySelector('.safe-bubble span').textContent === text,original);
      await get('.next-step').click();
      await get('[data-step-to="1"]').click();
      await page.waitForFunction(()=>document.querySelector('.safe-bubble span').textContent.length > 1);
      assert.notEqual(await message.innerText(),encrypted);
      page.off('request',record);
      assert.deepEqual(requests,[]);
      assert.equal(await page.evaluate(()=>document.getAnimations().length),0);
      assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width);
      await get('#faq summary').first().click();
      assert.equal(await get('#faq details[open]').count(),1);
      await get('[data-platform="android"] summary').click();
      assert.match(await get('[data-platform="android"] .distribution code').innerText(),/^[a-f0-9]{64}$/);
      if (width === 1440) {
        const manifest = await (await page.request.get(new URL('download/version.json',base).href)).json();
        for (const [platform,meta] of Object.entries({android:manifest,ios:manifest.ios,windows:manifest.windows})) {
          const card = get('[data-platform="'+platform+'"] .distribution');
          if (platform !== 'android') {
            await card.locator('.pill').click();
            assert.match(await get('dialog[open] p').innerText(),/не подписан/);
          }
          const link = platform === 'android' ? card.locator('a[download]') : get('dialog a[download]');
          const [download] = await Promise.all([page.waitForEvent('download'),link.click()]);
          assert.equal(download.suggestedFilename(),meta.file);
          const hash = createHash('sha256');
          for await (const part of fs.createReadStream(await download.path())) hash.update(part);
          assert.equal(hash.digest('hex'),meta.sha256);
          await download.delete();
          console.log(platform,'download verified');
        }
        await page.route('**/download/version.json', route => route.fulfill({json:{...manifest,file:'https://example.com/nexus.apk'}}));
        await page.reload();
        await page.waitForSelector('.distribution a[href^="mailto:"]');
        assert.equal(await get('.distribution a[download]').count(),0);
      }
      for (const doc of ['security','privacy','terms','changelog','404','u']) {
        await page.goto(new URL(doc+'.html',base).href);
        await page.evaluate(()=>document.fonts.ready);
        assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width,doc+' overflow at '+width);
      }
      await page.close();
      console.log(width,'passed');
    }
    for (const [platform,userAgent] of [
      ['windows','Mozilla/5.0 (Windows NT 10.0; Win64; x64)'],
      ['android','Mozilla/5.0 (Linux; Android 15; Pixel 8)'],
      ['ios','Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X)'],
      [null,'Mozilla/5.0 (X11; Linux x86_64)']
    ]) {
      const p=await browser.newPage({userAgent,colorScheme:'dark',viewport:{width:320,height:750}});
      p.on('pageerror',e=>errors.push(e.message));
      p.on('download',()=>errors.push('Unexpected download'));
      await p.goto(base.href);
      await p.waitForSelector('.distribution details',{state:'attached'});
      assert.equal(await p.locator('html').getAttribute('data-theme'),'dark');
      assert.equal(await p.locator('.suggested').count(),platform ? 1 : 0);
      if(platform) assert.equal(await p.locator('[data-platform]').first().getAttribute('data-platform'),platform);
      assert.equal(await p.locator('.distribution details').count(),3);
      assert.ok(await p.evaluate(()=>document.querySelector('.hero-buttons').getBoundingClientRect().right <= innerWidth));
      await p.locator('.theme').click();
      assert.equal(await p.locator('html').getAttribute('data-theme'),'light');
      assert.ok(await p.evaluate(()=>getComputedStyle(document.querySelector('.chat .msg')).animationName === 'message-in'));
      await p.evaluate(()=>scrollTo({top:210,behavior:'instant'}));
      await p.waitForFunction(()=>parseFloat(document.querySelector('.alps').style.translate.split(' ')[1])>0);
      await p.emulateMedia({reducedMotion:'reduce'});
      await p.waitForFunction(()=>document.querySelector('.alps').style.translate==='');
      await p.close();
    }
    console.log('Platform selection, animations and reduced motion passed');
    assert.deepEqual(errors,[]);
  } finally { await browser.close(); }
})().catch(err=>{console.error(err);process.exitCode=1;});
