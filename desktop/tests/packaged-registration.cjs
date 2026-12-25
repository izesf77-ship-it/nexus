'use strict';
// This is a Playwright-only test harness, never bundled in the app. It redirects
// the disposable application's main-process core to a loopback-only fake API.
// The real renderer, preload, IPC validation, safeStorage, crypto and MLS
// executable are unchanged. No email, credentials or requests reach production.
const assert=require('node:assert/strict');
const crypto=require('node:crypto');
const http=require('node:http');
const {once}=require('node:events');
const USER='01J8Z9K3M4N5P6Q7R8S9T0V1W2', INTENT='01J8Z9K3M4N5P6Q7R8S9T0V1W3';
const username='fixture_user', email='fixture@example.test';
const user={id:USER,username,display_name:'Fixture User',created_at:'2025-01-02T03:04:05Z'};
const tokens={access_token:'fixture-access',refresh_token:'fixture-refresh',session_id:'fixture-session'};
function decodeKey(text){
 const alphabet='ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';let bits=0,v=0;const out=[];
 for(const c of text.replace(/\s/g,'')){const n=alphabet.indexOf(c);assert.ok(n>=0);v=(v<<5)|n;bits+=5;if(bits>=8){bits-=8;out.push((v>>bits)&255);v&=(1<<bits)-1;}}
 assert.equal(out.length,20);return Buffer.from(out);
}
async function registrationSmoke(application,page,profile){
 let registration,verified=false,logins=0,packages=0,device,serverError;
 const server=http.createServer(async(req,res)=>{
  try{
   const method=req.method, url=new URL(req.url,'http://127.0.0.1'), p=url.pathname;
   let chunks=[];for await(const chunk of req){chunks.push(chunk);assert.ok(chunks.reduce((n,x)=>n+x.length,0)<100000);}
   const body=chunks.length?JSON.parse(Buffer.concat(chunks).toString('utf8')):undefined;
   let response;
   if(method==='GET'&&p==='/v1/config')response={email:{configured:true},captcha:{enabled:false}};
   else if(method==='POST'&&p==='/v1/registrations'){
    assert.equal(registration,undefined);assert.equal(body.username,username);assert.equal(body.email,email);assert.equal(body.device.platform,'desktop');
    assert.equal(body.recovery.scheme,'hkdf-v1');assert.equal(body.recovery.escrow.cipher,'chacha20poly1305');assert.equal(Buffer.from(body.recovery.escrow.ciphertext,'base64').length,82);
    assert.equal(body.recovery_key,undefined);assert.equal(body.recovery.key,undefined);
    registration=body;response={intent_id:INTENT,email_masked:'f***@example.test',expires_in:900,resend_after:0};
   } else if(method==='GET'&&p==='/v1/registrations/'+INTENT)response={status:verified?'consumed':'pending',expires_in:900};
   else if(method==='POST'&&p==='/v1/registrations/'+INTENT+'/verify'){
    assert.ok(registration);assert.equal(body.code,'123456');verified=true;response={user_id:USER,username};
   } else if(method==='POST'&&p==='/v1/recovery/fetch'){
    assert.ok(verified);assert.equal(body.username,username);assert.equal(body.auth_secret,registration.recovery.auth_secret);response={account_id:USER,ticket:'fixture-ticket',escrow:registration.recovery.escrow};
   } else if(method==='GET'&&p==='/v1/lookup/username/'+username)response=user;
   else if(method==='POST'&&p==='/v1/auth/login'){
    assert.equal(body.recovery_ticket,'fixture-ticket');assert.equal(body.username,username);assert.equal(body.device.device_id,registration.device.device_id);
    assert.equal(body.device.public_key,registration.account_public_key);assert.equal(body.recovery_key,undefined);
    const pub=crypto.createPublicKey({key:Buffer.concat([Buffer.from('302a300506032b6570032100','hex'),Buffer.from(body.device.public_key,'base64')]),format:'der',type:'spki'});
    const canonical=['nexus-device-v1',USER,body.device.device_id,body.device.public_key,body.device.issued_at].join('|');
    assert.ok(crypto.verify(null,Buffer.from(canonical),pub,Buffer.from(body.device.certificate,'base64')));
    device=body.device.device_id;logins++;response={user,device:{id:device},tokens};
   } else if(p==='/v1/devices/'+device+'/keypackages'&&method==='GET')response={available:0};
   else if(p==='/v1/devices/'+device+'/keypackages'&&method==='POST'){assert.ok(Buffer.from(body.key_package,'base64').length>64);packages++;response={};}
   else if(method==='GET'&&p==='/v1/users/me')response=user;
   else if(method==='POST'&&p==='/v1/auth/refresh')response=tokens;
   else if(method==='POST'&&p==='/v1/auth/logout')response={};
   else if(method==='GET'&&p==='/v1/chats')response=[];
   else if(method==='GET'&&p==='/v1/sync')response={events:[],head_seq:0};
   else if(method==='GET'&&p==='/v1/me/appearance')response={appearance:null};
   else if(method==='POST'&&p==='/v1/ws-ticket')response={}; // do not open even a fixture socket
   else {res.writeHead(404,{'Content-Type':'application/json'});res.end(JSON.stringify({code:'fixture_route_unavailable'}));return;}
   res.writeHead(200,{'Content-Type':'application/json'});res.end(JSON.stringify(response));
  }catch(e){serverError=e;res.writeHead(500,{'Content-Type':'application/json'});res.end('{"code":"fixture_failure"}');}
 });
 server.listen(0,'127.0.0.1');await once(server,'listening');
 const base='http://127.0.0.1:'+server.address().port;
 try{
  // Locate the actual loaded CJS class from app.asar using the main process's
  // loader. Only request destination is changed, not the method's behavior.
  const nativeCipherAvailable=await application.evaluate(({app},{base,profile})=>{
   const path=process.getBuiltinModule('node:path');
   if(!app.isPackaged||path.resolve(app.getPath('userData')).toLowerCase()!==path.resolve(profile).toLowerCase())throw Error('Not a disposable packaged test profile');
   const load=process.getBuiltinModule('node:module').createRequire(path.join(app.getAppPath(),'package.json'));
   const {createNexusCore}=load('./electron/core.cjs');
   const dummy=createNexusCore({appDataPath:app.getPath('userData'),apiBase:base,cryptoAdapter:()=>{throw Error('unused fixture adapter')}});
   const proto=Object.getPrototypeOf(dummy),original=proto.request;
   proto.request=function(...args){this.base=base;return original.apply(this,args)};
   // Probe the former platform operation on synthetic bytes. Its presence on
   // the runner is not required: the new provider is independent of it.
   try{const c=load('node:crypto').createCipheriv('chacha20-poly1305',Buffer.alloc(32),Buffer.alloc(12),{authTagLength:16});c.final();c.getAuthTag();return true;}catch{return false;}
  },{base,profile});
  console.log('Former native ChaCha operation available in this Electron runtime:',nativeCipherAvailable);
  await page.getByRole('button',{name:'Создать аккаунт Nexus'}).click();
  const dialog=page.getByRole('dialog',{name:'Регистрация Nexus'});
  await dialog.getByLabel('Имя пользователя',{exact:true}).fill(username);
  await dialog.getByLabel('Имя',{exact:true}).fill(user.display_name);
  await dialog.getByLabel('Email',{exact:true}).fill(email);
  await dialog.getByRole('button',{name:'Получить код',exact:true}).click();
  await dialog.getByLabel('Код из письма',{exact:true}).waitFor({timeout:30000});
  assert.ok(registration,'Registration POST must reach the local fixture');
  await dialog.getByLabel('Код из письма',{exact:true}).fill('123456');
  await dialog.getByRole('button',{name:'Подтвердить email',exact:true}).click();
  const recoveryDialog=page.getByRole('dialog',{name:'Новый ключ восстановления'});
  await recoveryDialog.waitFor({timeout:30000});
  const signed=await page.evaluate(()=>window.nexus.status());
  assert.equal(signed.authenticated,true);assert.equal(signed.cryptoReady,true);assert.equal(signed.user.id,USER);
  assert.equal(logins,1);assert.ok(packages>=1);
  // Only synthetic fixture recovery key is read. Do not log or screenshot it.
  await recoveryDialog.getByRole('button',{name:'Показать новый ключ'}).click();
  const keyText=await recoveryDialog.getByLabel('Новый ключ',{exact:true}).textContent();
  const key=decodeKey(keyText);let derived,plain;
  assert.ok(!JSON.stringify(registration).includes(keyText.replace(/\s/g,'')));
  assert.equal(await application.evaluate(({app},key)=>{
   const fs=process.getBuiltinModule('node:fs'),path=process.getBuiltinModule('node:path');
   const dir=path.join(app.getPath('userData'),'nexus-secure-v1');
   const files=fs.readdirSync(dir).filter(name=>name.endsWith('.bin'));
   return files.includes('recovery-presentation.bin')&&files.includes('session.bin')&&
     files.every(name=>!fs.readFileSync(path.join(dir,name)).includes(Buffer.from(key)));
  },keyText.replace(/\s/g,'')),true);
  try{
   const escrow=registration.recovery.escrow;
   derived=Buffer.from(crypto.hkdfSync('sha256',key,Buffer.from(escrow.kdf_salt,'base64'),Buffer.from('nexus.escrow.v1'),32));
   const blob=Buffer.from(escrow.ciphertext,'base64'),d=crypto.createDecipheriv('chacha20-poly1305',derived,Buffer.from(escrow.nonce,'base64'),{authTagLength:16});
   d.setAAD(Buffer.from('nexus-escrow-v1|'+username));d.setAuthTag(blob.subarray(-16));
   plain=Buffer.concat([d.update(blob.subarray(0,-16)),d.final()]);
   assert.equal(plain.length,66);assert.equal(plain[0],1);assert.equal(plain[1],1);
   const priv=crypto.createPrivateKey({key:Buffer.concat([Buffer.from('302e020100300506032b657004220420','hex'),plain.subarray(2,34)]),format:'der',type:'pkcs8'});
   const pub=crypto.createPublicKey(priv).export({format:'der',type:'spki'}).subarray(-32);
   assert.equal(pub.toString('base64'),registration.account_public_key);
   assert.ok(crypto.timingSafeEqual(plain.subarray(34),crypto.createHash('sha256').update(pub).digest()));
   assert.equal(escrow.fingerprint,plain.subarray(34).toString('base64'));
   assert.equal(registration.recovery.auth_secret,Buffer.from(crypto.hkdfSync('sha256',key,Buffer.from('nexus-recovery-auth-v1|'+username),Buffer.from('nexus.auth.v1'),32)).toString('base64'));
  }finally{key.fill(0);derived?.fill(0);plain?.fill(0);}
  await recoveryDialog.getByLabel('Повторите сохранённый ключ',{exact:true}).fill(keyText);
  await recoveryDialog.getByRole('button',{name:'Подтвердить сохранение',exact:true}).click();
  await recoveryDialog.waitFor({state:'detached'});
  await page.evaluate(()=>window.nexus.signOut());
  const again=await page.evaluate(({username,keyText})=>window.nexus.signIn({username,recoveryKey:keyText}),{username,keyText});
  assert.equal(again.authenticated,true);assert.equal(again.cryptoReady,true);assert.equal(logins,2);
  await page.evaluate(()=>window.nexus.signOut());
  assert.equal((await page.evaluate(()=>window.nexus.status())).authenticated,false);
  if(serverError)throw serverError;
  await page.reload();await page.getByRole('heading',{name:'С возвращением'}).waitFor({timeout:30000});
  console.log('Packaged/installed actual registration UI, OTP, independent escrow verification and recovery login passed (loopback only).');
 }finally{
  // Redirect stays loopback-only until the disposable app closes; even an
  // unexpected background request cannot reach the production API.
  server.closeAllConnections();await new Promise(resolve=>server.close(resolve));
 }
}
module.exports={registrationSmoke};
