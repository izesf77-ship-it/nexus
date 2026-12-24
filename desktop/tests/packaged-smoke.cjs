'use strict';
// Run only on an actual Windows build runner with the unpacked executable.
const { _electron }=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
(async()=>{
 const executable=process.argv[2];if(!executable||!fs.existsSync(executable))throw Error('Packaged executable missing');
 const profile=fs.mkdtempSync(path.join(os.tmpdir(),'nexus-smoke-'));
 let application;
 try{
  application=await _electron.launch({executablePath:path.resolve(executable),args:[`--user-data-dir=${profile}`,'--disable-gpu'],timeout:60000});
  const page=await application.firstWindow({timeout:60000});
  await page.getByRole('heading',{name:'С возвращением'}).waitFor({timeout:30000});
  const keys=await page.evaluate(()=>({node:typeof window.require,process:typeof window.process,api:Object.keys(window.nexus||{}).sort()}));
  assert.equal(keys.node,'undefined');assert.equal(keys.process,'undefined');
  assert.deepEqual(keys.api,['listChats','messages','sendMessage','signIn','signOut','status','searchUsers','createDirectChat','markRead','listDevices','getProfile','updateProfile','getAppearance','putAppearance','setReaction','deleteMessage','editMessage','updateChat','sendAttachment','downloadAttachment','listFeed','feedCreatePost','feedLike','feedBookmark','feedRepost','feedFollow','feedComments','feedUpdatePost','feedDeletePost','createGroup','chatMembers','requestMicrophone','requestVideoNote','syncUpdates','registrationConfig','getPendingRegistration','resendRegistration','cancelRegistration','resumeRegistration','getRecoveryPresentation','recoveryStatus','startRegistration','verifyRegistration','confirmRecoveryPresentation','rotateRecovery','revokeDevice','getUserProfile','forwardMessage','loadOlder','getDraft','saveDraft','getAvatar','uploadAvatar','deleteAvatar','listStickers','getSticker','importSticker','removeSticker','blockUser','reportUser','reportMessage','getEmailStatus','getRestrictions','listContacts','startEmailChange','createAppeal','feedSearch','feedHashtag','feedChannel','resendEmailChange','feedProfile','getFeedMedia','deleteContact','feedCreateChannel','confirmEmailChange','feedUserPosts','feedChannelPosts','feedFollowChannel','addContact','getNotificationSettings','getCacheInfo','takeThemeLink','setNotificationSettings','clearDecryptedCache','makeThemeLink','feedTrends','feedPreferences','feedUploadMedia','feedPutPreferences','feedFeedback','feedPin','listSharedMedia','previewChat','getChatAppearance','getLocalChatAppearance','setChatAppearance'].sort());
  const s=await page.evaluate(()=>window.nexus.status());assert.equal(s.authenticated,false);
  // New read-only and local style IPC must not disclose a chat to a signed-out renderer.
  await assert.rejects(page.evaluate(()=>window.nexus.previewChat('01J8Z9K3M4N5P6Q7R8S9T0V1W4')));
  await assert.rejects(page.evaluate(()=>window.nexus.getLocalChatAppearance('01J8Z9K3M4N5P6Q7R8S9T0V1W4')));
  await page.getByRole('button',{name:'Посмотреть интерфейс'}).click();await page.getByRole('heading',{name:'Nexus Team'}).waitFor();
  await page.screenshot({path:'evidence/nexus-windows-packaged.png'});
  assert.equal(await application.evaluate(({app})=>app.isPackaged),true);
  console.log('Packaged Windows application launched; isolated preload and demo navigation passed.');
 }finally{if(application)await application.close();fs.rmSync(profile,{recursive:true,force:true});}
})().catch(err=>{console.error(err);process.exit(1)});
