'use strict';
// Run on a disposable Windows build runner, against either the unpacked or installed executable.
const { _electron }=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
(async()=>{
 const executable=process.argv[2], evidenceLabel=process.argv[3]==='installed'?'installed':'packaged';if(!executable||!fs.existsSync(executable))throw Error('Packaged executable missing');
 const profile=fs.mkdtempSync(path.join(os.tmpdir(),'nexus-smoke-'));
 let application;
 try{
  application=await _electron.launch({executablePath:path.resolve(executable),args:[`--user-data-dir=${profile}`,'--disable-gpu'],timeout:60000});
  const page=await application.firstWindow({timeout:60000});
  await page.getByRole('heading',{name:'С возвращением'}).waitFor({timeout:30000});
  const keys=await page.evaluate(()=>({node:typeof window.require,process:typeof window.process,api:Object.keys(window.nexus||{}).sort()}));
  assert.equal(keys.node,'undefined');assert.equal(keys.process,'undefined');
  assert.deepEqual(keys.api,['screenLock','onScreenLock','outgoingTimer','syncOrganizer','getOrganizer','saveOrganizer','sendScheduled','listChats','savedMessages','messages','sendMessage','signIn','signOut','status','searchUsers','createDirectChat','markRead','listDevices','getProfile','updateProfile','getAppearance','putAppearance','setReaction','deleteMessage','editMessage','updateChat','sendAttachment','downloadAttachment','listFeed','feedCreatePost','feedLike','feedBookmark','feedRepost','feedFollow','feedComments','feedUpdatePost','feedDeletePost','createGroup','chatMembers','requestMicrophone','requestVideoNote','syncUpdates','registrationConfig','getPendingRegistration','resendRegistration','cancelRegistration','resumeRegistration','getRecoveryPresentation','recoveryStatus','startRegistration','verifyRegistration','confirmRecoveryPresentation','rotateRecovery','revokeDevice','getUserProfile','forwardMessage','loadOlder','getDraft','saveDraft','getAvatar','uploadAvatar','deleteAvatar','listStickers','getSticker','importSticker','removeSticker','blockUser','reportUser','reportMessage','getEmailStatus','getRestrictions','listContacts','startEmailChange','createAppeal','feedSearch','feedHashtag','feedChannel','resendEmailChange','feedProfile','getFeedMedia','deleteContact','feedCreateChannel','confirmEmailChange','feedUserPosts','feedChannelPosts','feedFollowChannel','addContact','getNotificationSettings','getCacheInfo','takePostLink','getDiagnosticsSnapshot','getDiagnosticLogs','clearDiagnosticLogs','takeThemeLink','setNotificationSettings','clearDecryptedCache','makeThemeLink','feedTrends','feedPreferences','feedUploadMedia','feedPutPreferences','feedFeedback','feedPin','listSharedMedia','searchLocal','previewChat','getChatAppearance','getLocalChatAppearance','setChatAppearance','markChatRead','renameChat','deleteDirectChat','feedMyChannels','feedCreateChannelInvite','feedRevokeChannelInvite','feedJoinChannel','feedPost','presenceSnapshot','sendTyping','getPresencePrivacy','setPresencePrivacy','listProfilePhotos','getProfilePhoto','addProfilePhoto','changeProfilePhoto','takeProfileLink','lookupProfileLink','getCallCapabilities','callHistory','pollCall','startCall','controlCall','callMediaGrant','onNotificationOpen','openMessageLink','listStickerPacks','getStickerPackItem','stickerPackAction','publicStickers'].sort());
  // Check that the isolated preload forwards only identifiers, never
  // Electron's event, extra payload fields or a generic IPC capability.
  await page.evaluate(()=>{
    window.noticeCalls=[];
    window.stopNotices=window.nexus.onNotificationOpen((...args)=>window.noticeCalls.push(args));
  });
  const target={owner:'owner',chatId:'room',messageId:'message'};
  const emit=()=>application.evaluate(({BrowserWindow},target)=>{
    BrowserWindow.getAllWindows()[0].webContents.send('nexus:openMessage',{...target,text:'unused'});
  },target);
  await emit();
  await page.waitForFunction(()=>window.noticeCalls.length===1);
  await page.evaluate(()=>window.stopNotices());
  await emit();
  assert.deepEqual(await page.evaluate(()=>window.nexus.screenLock('status')),{enabled:false,locked:false,wait:0});
  await assert.rejects(page.evaluate(()=>window.nexus.screenLock('enable','222222')));
  await page.evaluate(()=>window.nexus.status());
  assert.deepEqual(await page.evaluate(()=>window.noticeCalls),[[target]]);
  const s=await page.evaluate(()=>window.nexus.status());assert.equal(s.authenticated,false);
  assert.equal(await page.evaluate(()=>window.nexus.takePostLink()),null);
  const diagnostic=await page.evaluate(()=>window.nexus.getDiagnosticsSnapshot());assert.equal(diagnostic.client,'Nexus Desktop');assert.equal(diagnostic.packaged,true);assert.equal(diagnostic.sidecarPresent,true);assert.equal(diagnostic.version,require('../package.json').version);assert.equal(diagnostic.platform,'win32');assert.equal(diagnostic.architecture,'x64');
  await assert.rejects(page.evaluate(()=>window.nexus.callHistory()));
  await assert.rejects(page.evaluate(()=>window.nexus.startCall('01J8Z9K3M4N5P6Q7R8S9T0V1W4','audio')));
  await assert.rejects(page.evaluate(()=>window.nexus.listStickerPacks()));
  await assert.rejects(page.evaluate(()=>window.nexus.outgoingTimer("01J8Z9K3M4N5P6Q7R8S9T0V1W4","01J8Z9K3M4N5P6Q7R8S9T0V1W5",7)));
  await assert.rejects(page.evaluate(()=>window.nexus.syncOrganizer("01J8Z9K3M4N5P6Q7R8S9T0V1W4")));
  await assert.rejects(page.evaluate(()=>window.nexus.getOrganizer("01J8Z9K3M4N5P6Q7R8S9T0V1W4")));
  await assert.rejects(page.evaluate(()=>window.nexus.saveOrganizer("01J8Z9K3M4N5P6Q7R8S9T0V1W4","{}")));
  await assert.rejects(page.evaluate(()=>window.nexus.sendScheduled("01J8Z9K3M4N5P6Q7R8S9T0V1W4","01J8Z9K3M4N5P6Q7R8S9T0V1W5","test")));
  // Actual preload invokes only a bounded safe result in main; a failed action
  // produces real diagnostic metadata, not a fictional demo log.
  const diagLogs=await page.evaluate(()=>window.nexus.getDiagnosticLogs());
  assert.ok(diagLogs.entries.length>0&&diagLogs.entries.length<=200);
  assert.ok(diagLogs.entries.some(x=>x.area==='ipc'));
  for(const entry of diagLogs.entries){assert.ok(Number.isSafeInteger(entry.at));assert.ok(['info','warn','error'].includes(entry.level));assert.ok(Object.keys(entry).every(k=>['at','level','area','code','status'].includes(k)));}
  assert.equal(await page.evaluate(()=>window.nexus.clearDiagnosticLogs()),true);
  assert.deepEqual(await page.evaluate(()=>window.nexus.getDiagnosticLogs()),{entries:[],dropped:0});

  // New read-only and local style IPC must not disclose a chat to a signed-out renderer.
  await assert.rejects(page.evaluate(()=>window.nexus.previewChat('01J8Z9K3M4N5P6Q7R8S9T0V1W4')));
  await assert.rejects(page.evaluate(()=>window.nexus.getLocalChatAppearance('01J8Z9K3M4N5P6Q7R8S9T0V1W4')));
  await require('./packaged-registration.cjs').registrationSmoke(application,page,profile);
  await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();await page.getByRole('heading',{name:'Nexus Team'}).waitFor();
  await page.getByRole('button',{name:'Чаты',exact:true}).click({clickCount:3,delay:40});
  const logDialog=page.getByRole('dialog',{name:'Диагностика',exact:true});await logDialog.waitFor();
  await logDialog.getByText('Журнал недоступен в демо. Реальные записи не подставляются.').waitFor();
  await page.screenshot({path:`evidence/nexus-windows-${evidenceLabel}-diagnostics.png`});
  await page.keyboard.press('Escape');await logDialog.waitFor({state:'detached'});
  await page.locator('.app.winter-theme').waitFor();
  await page.screenshot({path:`evidence/nexus-windows-${evidenceLabel}-winter.png`});
  // Exercise the real packaged splitter, not just stylesheet dimensions.
  const splitter=page.getByRole('separator',{name:'Ширина списка чатов'});
  await splitter.focus();await splitter.press('Home');
  await page.locator('.workspace.compact-chats').waitFor();
  assert.equal(await splitter.getAttribute('aria-valuenow'),'82');
  assert.equal(await page.locator('.conversation .list-body').first().isVisible(),false);
  assert.equal(await page.locator('.conversation .avatar').first().isVisible(),true);
  await page.screenshot({path:`evidence/nexus-windows-${evidenceLabel}-compact.png`});
  await page.getByRole('button',{name:'Развернуть список чатов'}).click();
  assert.equal(await page.locator('.workspace.compact-chats').count(),0);
  assert.equal(await page.locator('.conversation .list-body').first().isVisible(),true);

  await page.getByRole('button',{name:'Настройки',exact:true}).click();
  await page.locator('.app.winter-theme').waitFor();
  await page.getByRole('button',{name:'Сменить тему'}).click();
  await page.locator('.app.theme-light.winter-theme').waitFor();
  await page.screenshot({path:`evidence/nexus-windows-${evidenceLabel}-winter-light.png`});
  await page.getByRole('button',{name:'Применить тему Nexus Desktop'}).click();
  assert.equal(await page.locator('.app.winter-theme').count(),0);
  await page.getByRole('button',{name:'Применить тему Новогодняя сказка'}).click();
  await page.locator('.app.winter-theme').waitFor();
  assert.equal(await application.evaluate(({app})=>app.isPackaged),true);
  assert.equal((await application.evaluate(({app})=>app.getPath('exe'))).toLowerCase(),path.resolve(executable).toLowerCase());
  console.log(`${evidenceLabel} Windows application launched; isolated preload, demo and winter theme switch passed.`);
 }finally{if(application)await application.close();fs.rmSync(profile,{recursive:true,force:true});}
})().catch(err=>{console.error(err);process.exit(1)});
