'use strict';
const {app, BrowserWindow, ipcMain, safeStorage, Menu, session, Notification,shell,dialog}=require('electron');
const path=require('node:path');
const {createNexusCore}=require('./core.cjs');
const {createPlatform}=require('./platform.cjs');
const {createProfileLinks}=require('./profile-links.cjs');
const profileLinks=createProfileLinks();
const {createPostLinks}=require('./post-links.cjs');
const postLinks=createPostLinks();
const {getLocalDiagnostics}=require('./diagnostics.cjs');
const {createDiagnosticLogs,installLogIPC}=require('./diagnostic-logs.cjs');
const logs=createDiagnosticLogs();
const fs=require('node:fs');
const {validateChatAppearance}=require('./chat-appearance.cjs');
const {validateLink}=require('./message-links.cjs');
const {attachmentMetadata}=require('./attachment-metadata.cjs');
const pathToFileURL=require('node:url').pathToFileURL;
const root=path.resolve(__dirname,'..');
const page=path.join(root,'dist','index.html');
const allowedUrl=pathToFileURL(page).href;
let screenGate, deferredOpen;
let window=null, core=null, microphoneUntil=0,videoUntil=0;
const platform=createPlatform({getCore:()=>core,getWindow:()=>window,Notification,
 openMessage(target) {
  if(screenGate?.status().locked){deferredOpen=target;return}
  const view=window?.webContents;
  if(view&&!view.isDestroyed()&&view.getURL()===allowedUrl)view.send('nexus:openMessage',target);
 }
});
const executable=process.platform==='win32'?'nexus-desktop-crypto.exe':'nexus-desktop-crypto';
const cryptoPath=app.isPackaged?path.join(process.resourcesPath,'native',executable):path.join(root,'native','target','release',executable);
app.setName('Nexus Desktop');
if(process.platform==='win32')app.setAppUserModelId('ru.zoomix.nexus.desktop');
if(!app.requestSingleInstanceLock()){app.quit();}else{
 platform.acceptThemeArgs(process.argv);profileLinks.acceptArgs(process.argv);postLinks.acceptArgs(process.argv);
 app.on('open-url',(event,url)=>{event.preventDefault();platform.acceptThemeLink(url);profileLinks.accept(url);postLinks.accept(url)});
 app.on('second-instance',(_event,argv)=>{platform.acceptThemeArgs(argv);profileLinks.acceptArgs(argv);postLinks.acceptArgs(argv);if(window){if(window.isMinimized())window.restore();window.focus()}});
 app.whenReady().then(async()=>{
  Menu.setApplicationMenu(null);
  if(app.isPackaged)app.setAsDefaultProtocolClient('nexus');
  try {core=await createNexusCore({appDataPath:app.getPath('userData'),safeStorage,cryptoExecutable:cryptoPath,logs});}
  catch {logs.record('error','app','core_unavailable');core=Object.freeze({status:async()=>({authenticated:false,cryptoReady:false,notice:'Локальное ядро не удалось запустить.'}),signIn:async()=>{throw Error('Локальное ядро недоступно. Установите полный пакет Nexus Desktop.')},signOut:async()=>{},listChats:async()=>[],messages:async()=>[],searchUsers:async()=>[],listDevices:async()=>[],createDirectChat:async()=>{throw Error('Локальное ядро недоступно.')},markRead:async()=>false,sendMessage:async()=>{throw Error('Безопасная отправка недоступна.')}});}
  if(typeof core.setNotificationHandler==='function'){core.setNotificationHandler((c,sound)=>platform.notify(c,sound));let inFlight=false;const background=setInterval(async()=>{if(inFlight||!window||window.isDestroyed()||window.isFocused())return;inFlight=true;try{const s=await core.status();if(s.authenticated&&s.cryptoReady&&(await core.getNotificationSettings()).enabled)await core.syncUpdates()}catch{/* ordinary renderer sync handles recovery */}finally{inFlight=false}},15000);app.once('before-quit',()=>clearInterval(background));}
  session.defaultSession.setPermissionRequestHandler((contents,permission,callback,details)=>callback(Boolean(window&&contents===window.webContents&&contents.getURL()===allowedUrl&&permission==='media'&&details.isMainFrame!==false&&Array.isArray(details.mediaTypes)&&details.mediaTypes.length>0&&details.mediaTypes.every(t=>t==='audio'&&(Date.now()<microphoneUntil||Date.now()<videoUntil)||t==='video'&&Date.now()<videoUntil))));
  session.defaultSession.setPermissionCheckHandler((contents,permission,_origin,details)=>Boolean(window&&contents===window.webContents&&contents.getURL()===allowedUrl&&permission==='media'&&details.isMainFrame!==false&&(details.mediaType==='audio'&&(Date.now()<microphoneUntil||Date.now()<videoUntil)||details.mediaType==='video'&&Date.now()<videoUntil)));
  const validateFrame=(event)=>{
   if(!window||event.sender!==window.webContents||event.senderFrame!==window.webContents.mainFrame||event.senderFrame.url!==allowedUrl)throw Error('Запрос отклонён.');
  };
  const publishGate=state=>{
   if(state.locked)microphoneUntil=videoUntil=0;
   if(window&&!window.isDestroyed()&&window.webContents.getURL()===allowedUrl)
    window.webContents.send('nexus:screenChanged',state);
  };
  try {screenGate=await require('./screen-lock.cjs').createScreenLock(core.storage,publishGate)}
  catch {screenGate={status:()=>({locked:true,enabled:true,unavailable:true,wait:0}),perform:()=>screenGate.status(),lock:()=>{}}}
  const validate=event=>{
   validateFrame(event);
   if(screenGate.status().locked)throw Error('Nexus заблокирован');
  };
  const power=require('electron').powerMonitor;
  power.on('lock-screen',screenGate.lock);
  power.on('suspend',screenGate.lock);
  // The trusted main process is the only writer. Never log channel names,
  // arguments, exceptions or raw frame URLs. Invalid top-frame/IPC inputs are
  // represented solely by a bounded failure category.
  const handle=(channel,fn)=>ipcMain.handle(channel,async(...args)=>{
   const generation=logs.generation();try{return await fn(...args)}catch(e){logs.failure('ipc',e,generation);throw e}
  });
  handle('nexus:screenLock',async(event,action,pin)=>{
   validateFrame(event);
   if(action==='enable'){
    validate(event);
    if(!(await core.status()).authenticated)throw Error('Сначала войдите в Nexus');
   }
   return screenGate.perform(action,pin);
  });
  handle('nexus:resumeNotification',event=>{
   validate(event);
   if(deferredOpen){const target=deferredOpen;deferredOpen=null;window.webContents.send('nexus:openMessage',target)}
  });
  installLogIPC({ipcMain,validate,logs});
  const text=(value,max,name)=>{if(typeof value!=='string'||value.length>max||!value.trim())throw Error(`Некорректное поле: ${name}`);return value;};
  handle('nexus:status',async event=>{validate(event);return core.status()});
  handle('nexus:signIn',async(event,data)=>{validate(event);if(!data||typeof data!=='object')throw Error('Некорректные данные входа.');return core.signIn({username:text(data.username,32,'username'),recoveryKey:text(data.recoveryKey,256,'recovery key')})});
  handle('nexus:signOut',async event=>{validate(event);microphoneUntil=0;videoUntil=0;deferredOpen=null;profileLinks.clear();postLinks.clear();await core.signOut()});
  handle('nexus:listChats',async event=>{validate(event);return core.listChats()});
  handle('nexus:savedMessages',async event=>{validate(event);return core.savedMessages()});
  handle('nexus:messages',async(event,chatId)=>{validate(event);return core.messages(text(chatId,128,'chat ID'))});
  handle('nexus:sendMessage',async(event,chatId,body,data)=>{validate(event);const p=data===undefined?{}:object(data);return core.sendMessage(text(chatId,128,'chat ID'),text(body,16384,'message'),{replyTo:optional(p.replyTo,128)})});
  handle('nexus:searchUsers',async(event,query)=>{validate(event);return core.searchUsers(text(query,64,'search'))});
  handle('nexus:createDirectChat',async(event,id)=>{validate(event);return core.createDirectChat(text(id,128,'peer ID'))});
  handle('nexus:markRead',async(event,id,seq)=>{validate(event);if(!Number.isSafeInteger(seq)||seq<1)throw Error('Некорректный номер сообщения.');return core.markRead(text(id,128,'chat ID'),seq)});
  handle('nexus:listDevices',async event=>{validate(event);return core.listDevices()});
  const object=value=>{if(!value||typeof value!=='object'||Array.isArray(value))throw Error('Некорректный запрос.');return value;};
  const optional=(v,max)=>v==null?undefined:typeof v==='string'&&v.length<=max?v:(()=>{throw Error('Некорректное поле.');})();
  const boolean=v=>{if(typeof v!=='boolean')throw Error('Некорректное логическое значение.');return v;};
  const id=v=>text(v,128,'ID');
  const items=(v,limit)=>{if(!Array.isArray(v)||v.length>limit)return (()=>{throw Error('Некорректный список.')})();return v.map(id)};
  app.once('before-quit',()=>core?.stopPresence?.());
  const method=async(name,...args)=>{if(typeof core[name]!=='function')throw Error('Эта функция пока не поддерживается ядром.');return core[name](...args);};
  require('./call-ipc.cjs').installCallIPC({ipcMain:{handle},validate,method,allowMedia:kind=>{microphoneUntil=Date.now()+15000;videoUntil=kind==='video'?microphoneUntil:0}});
  for(const name of ['syncUpdates','registrationConfig','getPendingRegistration','resendRegistration','cancelRegistration','resumeRegistration','getRecoveryPresentation','recoveryStatus'])handle('nexus:'+name,async event=>{validate(event);return method(name)});
  handle('nexus:startRegistration',async(event,data)=>{validate(event);const p=object(data);return method('startRegistration',{username:text(p.username,32,'username'),email:text(p.email,254,'email'),displayName:optional(p.displayName,64)})});
  handle('nexus:verifyRegistration',async(event,code)=>{validate(event);return method('verifyRegistration',text(code,6,'code'))});
  handle('nexus:confirmRecoveryPresentation',async(event,key)=>{validate(event);return method('confirmRecoveryPresentation',text(key,256,'recovery key'))});
  handle('nexus:rotateRecovery',async(event,data)=>{validate(event);const p=object(data);return method('rotateRecovery',{currentKey:text(p.currentKey,256,'recovery key'),confirmed:boolean(p.confirmed)})});
  handle('nexus:revokeDevice',async(event,data)=>{validate(event);const p=object(data);return method('revokeDevice',{deviceId:id(p.deviceId),currentKey:text(p.currentKey,256,'recovery key'),confirmed:boolean(p.confirmed)})});
  handle('nexus:getUserProfile',async(event,uid)=>{validate(event);return method('getUserProfile',id(uid))});
  handle('nexus:presenceSnapshot',async(event,cid)=>{validate(event);return method('presenceSnapshot',cid==null?null:id(cid))});
  handle('nexus:sendTyping',async(event,cid,kind)=>{validate(event);if(!['text','voice','photo','none'].includes(kind))throw Error('Неверное действие');return method('sendTyping',id(cid),kind)});
  handle('nexus:getPresencePrivacy',async event=>{validate(event);return method('getPresencePrivacy')});
  handle('nexus:setPresencePrivacy',async(event,data)=>{validate(event);const p=object(data);return method('setPresencePrivacy',{privacy:text(p.privacy,16,'privacy'),allow:items(p.allow,500),never:items(p.never,500)})});
  handle('nexus:listProfilePhotos',async(event,uid)=>{validate(event);return method('listProfilePhotos',id(uid))});
  handle('nexus:getProfilePhoto',async(event,uid,mid)=>{validate(event);return method('getProfilePhoto',id(uid),id(mid))});
  handle('nexus:addProfilePhoto',async(event,data)=>{validate(event);const p=object(data);if(!(p.bytes instanceof Uint8Array)||p.bytes.byteLength<1||p.bytes.byteLength>4*1024*1024||!['image/jpeg','image/png'].includes(p.mime))throw Error('Изображение не поддерживается');return method('addProfilePhoto',{owner:id(p.owner),confirmed:boolean(p.confirmed),mime:p.mime,bytes:p.bytes})});
  handle('nexus:changeProfilePhoto',async(event,data)=>{validate(event);const p=object(data);return method('changeProfilePhoto',{owner:id(p.owner),photoId:id(p.photoId),remove:boolean(p.remove),confirmed:boolean(p.confirmed)})});
  handle('nexus:takeProfileLink',async event=>{validate(event);if(!(await core.status()).authenticated)return null;return profileLinks.take()});
  handle('nexus:lookupProfileLink',async(event,username)=>{validate(event);return method('lookupProfileLink',text(username,32,'username'))});

  handle('nexus:forwardMessage',async(event,data)=>{validate(event);const p=object(data);if(p.includeStickerPack!==undefined&&typeof p.includeStickerPack!=='boolean')throw Error('Некорректный выбор пересылки набора');return method('forwardMessage',{sourceChatId:id(p.sourceChatId),targetChatId:id(p.targetChatId),messageId:id(p.messageId),includeStickerPack:p.includeStickerPack===true})});
  handle('nexus:loadOlder',async(event,chat,before,limit)=>{validate(event);if(!Number.isSafeInteger(before)||before<1||limit!==undefined&&(!Number.isSafeInteger(limit)||limit<1||limit>100))throw Error('Некорректная страница переписки');return method('loadOlder',id(chat),before,limit)});
  handle('nexus:outgoingTimer',async(event,owner,cid,n)=>{validate(event);return method('outgoingTimer',id(owner),id(cid),n)});
  handle('nexus:syncOrganizer',async(event,owner)=>{validate(event);return method('syncOrganizer',id(owner))});
  handle('nexus:getOrganizer',async(event,owner)=>{validate(event);return method('getOrganizer',id(owner))});
  handle('nexus:saveOrganizer',async(event,owner,raw)=>{validate(event);return method('saveOrganizer',id(owner),text(raw,2000000,'organizer'))});
  handle('nexus:sendScheduled',async(event,owner,cid,raw,reply)=>{validate(event);return method('sendScheduled',id(owner),id(cid),text(raw,16384,'message'),optional(reply,128))});
  handle('nexus:getDraft',async(event,chat)=>{validate(event);return method('getDraft',id(chat))});
  handle('nexus:saveDraft',async(event,chat,body)=>{validate(event);return method('saveDraft',id(chat),optional(body,16384)||'')});
  for(const name of ['deleteAvatar','listStickers'])handle('nexus:'+name,async event=>{validate(event);return method(name)});
  for(const name of ['getAvatar','getSticker','removeSticker'])handle('nexus:'+name,async(event,uid)=>{validate(event);return method(name,id(uid))});
  for(const name of ['uploadAvatar','importSticker'])handle('nexus:'+name,async(event,data)=>{validate(event);const p=object(data),max=name==='uploadAvatar'?4*1024*1024:2*1024*1024;if(!(p.bytes instanceof Uint8Array)||p.bytes.byteLength<1||p.bytes.byteLength>max||!['image/jpeg','image/png'].includes(p.mime))throw Error('Изображение не поддерживается');return method(name,{name:text(p.name,255,'name'),mime:p.mime,bytes:p.bytes})});
  handle('nexus:blockUser',async(event,uid,on)=>{validate(event);return method('blockUser',id(uid),boolean(on))});
  handle('nexus:reportUser',async(event,uid,category,note)=>{validate(event);return method('reportUser',id(uid),text(category,64,'category'),optional(note,1000))});
  handle('nexus:reportMessage',async(event,mid,category)=>{validate(event);return method('reportMessage',id(mid),text(category,64,'category'))});
  for(const name of ['getEmailStatus','getRestrictions','listContacts'])handle('nexus:'+name,async event=>{validate(event);return method(name)});
  for(const [name,max] of [['startEmailChange',254],['createAppeal',1000],['feedSearch',128],['feedHashtag',32],['feedChannel',64]])handle('nexus:'+name,async(event,x)=>{validate(event);return method(name,text(x,max,'value'))});
  for(const name of ['resendEmailChange','feedProfile','getFeedMedia','deleteContact'])handle('nexus:'+name,async(event,x)=>{validate(event);return method(name,id(x))});
  handle('nexus:confirmEmailChange',async(event,x,c)=>{validate(event);return method('confirmEmailChange',id(x),text(c,6,'code'))});
  handle('nexus:feedCreateChannel',async(event,x)=>{validate(event);const p=object(x);return method('feedCreateChannel',{handle:text(p.handle,32,'handle'),title:text(p.title,64,'title'),description:optional(p.description,512)||'',isPrivate:boolean(p.isPrivate)})});
  handle('nexus:feedUserPosts',async(event,uid,tab,before)=>{validate(event);if(!['posts','replies','media'].includes(tab))throw Error('Неверная вкладка');return method('feedUserPosts',id(uid),tab,optional(before,64))});
  handle('nexus:feedChannelPosts',async(event,cid,before)=>{validate(event);return method('feedChannelPosts',id(cid),optional(before,64))});
  handle('nexus:feedMyChannels',async event=>{validate(event);return method('feedMyChannels')});
  for(const name of ['feedCreateChannelInvite','feedRevokeChannelInvite','feedPost'])handle('nexus:'+name,async(event,x)=>{validate(event);return method(name,id(x))});
  handle('nexus:feedJoinChannel',async(event,code)=>{validate(event);return method('feedJoinChannel',text(code,32,'invite code'))});
  handle('nexus:feedFollowChannel',async(event,cid,on)=>{validate(event);return method('feedFollowChannel',id(cid),boolean(on))});
  handle('nexus:addContact',async(event,uid,alias)=>{validate(event);return method('addContact',id(uid),optional(alias,64)||'')});
  for(const name of ['getNotificationSettings','getCacheInfo'])handle('nexus:'+name,async event=>{validate(event);return method(name)});
  handle('nexus:setNotificationSettings',async(event,data)=>{validate(event);const p=object(data);return method('setNotificationSettings',{enabled:boolean(p.enabled),...(p.sound!==undefined?{sound:boolean(p.sound)}:{})})});
  handle('nexus:clearDecryptedCache',async(event,data)=>{validate(event);return method('clearDecryptedCache',{confirmed:boolean(object(data).confirmed)})});
  handle('nexus:takePostLink',async event=>{validate(event);if(!(await core.status()).authenticated)return null;return postLinks.take()});
  handle('nexus:getDiagnosticsSnapshot',async event=>{validate(event);return getLocalDiagnostics({app,safeStorage,sidecarExists:()=>fs.existsSync(cryptoPath)})});
  handle('nexus:takeThemeLink',async event=>{validate(event);return platform.takeThemeLink()});
  handle('nexus:makeThemeLink',async(event,data)=>{validate(event);const p=object(data);if(JSON.stringify(p).length>65536)throw Error('Тема слишком большая');return platform.makeThemeLink(p)});
  handle('nexus:feedUploadMedia',async(event,data)=>{validate(event);const p=object(data);if(!(p.bytes instanceof Uint8Array)||p.bytes.byteLength<1||p.bytes.byteLength>32*1024*1024||!['image/jpeg','image/png','video/mp4','video/quicktime'].includes(p.mime))throw Error('Неподдерживаемое публичное медиа');return method('feedUploadMedia',{name:text(p.name,255,'name'),mime:p.mime,bytes:p.bytes})});
  for(const name of ['feedTrends','feedPreferences'])handle('nexus:'+name,async event=>{validate(event);return method(name)});
  handle('nexus:feedPutPreferences',async(event,data)=>{validate(event);const p=object(data);if(!Array.isArray(p.interests)||p.interests.length>30)throw Error('Некорректные интересы');return method('feedPutPreferences',{interests:p.interests.map(x=>text(x,64,'interest')),recommendations:boolean(p.recommendations),autoplay:text(p.autoplay,16,'autoplay')})});
  handle('nexus:feedFeedback',async(event,data)=>{validate(event);const p=object(data);if(!['post','author','channel','topic'].includes(p.targetType)||!['not_interested','less','more','mute','report'].includes(p.kind))throw Error('Неподдерживаемое действие');return method('feedFeedback',{targetType:p.targetType,targetId:id(p.targetId),kind:p.kind,note:optional(p.note,1000)})});
  handle('nexus:feedPin',async(event,p,on)=>{validate(event);return method('feedPin',id(p),boolean(on))});
  handle('nexus:searchLocal',async(event,owner,q,offset,saved)=>{validate(event);return method('searchLocal',id(owner),text(q,256,'поиск'),offset,saved==='group'||saved==='direct'?saved:saved===true)});
  handle('nexus:previewChat',async(event,chat)=>{validate(event);return method('previewChat',id(chat))});
  handle('nexus:listStickerPacks',async event=>{validate(event);return method('listStickerPacks')});
  handle('nexus:getStickerPackItem',async(event,pack,item)=>{validate(event);return method('getStickerPackItem',text(pack,64,'pack'),text(item,96,'item'))});
  handle('nexus:publicStickers',async(event,act,item)=>{validate(event);if(act==='check'){if(!(item instanceof Uint8Array)||item.length>524288)throw Error('Размер стикера');return require('./sticker-format.cjs').inspect(Buffer.from(item),'image/png')}if(!['sync','cached','favorite','unfavorite','recent','install','first','remove','local','send','preview','animation'].includes(act))throw Error('Неизвестная операция');return method('publicStickers',act,['sync','cached'].includes(act)?'':text(item,64,'sticker'))});
  handle('nexus:stickerPackAction',async(event,action,data)=>{validate(event);const p=object(data??{});if(!['create','sync','saveMessagePack','favorite','recent','publish','rename','edit','remove'].includes(action))throw Error('Неизвестная операция набора');let clean={};if(['publish','rename','edit','remove','favorite','recent'].includes(action))clean.packId=text(p.packId,64,'pack');if(['favorite','recent'].includes(action))clean.stickerId=text(p.stickerId,96,'sticker');if(['create','rename'].includes(action))clean.title=text(p.title,80,'title');if(action==='create'){if(!Array.isArray(p.stickers)||p.stickers.length>50)throw Error('Неверный список стикеров');clean.stickers=p.stickers.map(x=>text(x,96,'sticker'))}if(action==='edit'){if(!Array.isArray(p.keep)||!Array.isArray(p.add)||p.keep.length+p.add.length>100)throw Error('Некорректный состав набора');clean.keep=p.keep.map(x=>text(x,96,'sticker'));clean.add=p.add.map(x=>text(x,96,'local sticker'))}if(action==='saveMessagePack'){clean.chatId=id(p.chatId);clean.messageId=id(p.messageId)}return method('stickerPackAction',action,clean)});
  handle('nexus:openMessageLink',async(event,raw)=>{validate(event);const url=validateLink(raw);const result=await dialog.showMessageBox(window,{type:'question',title:'Внешняя ссылка',message:'Открыть ссылку в браузере?',detail:url,buttons:['Отмена','Открыть'],defaultId:0,cancelId:0,noLink:true});if(result.response!==1)return false;await shell.openExternal(url);return true});
  handle('nexus:listSharedMedia',async(event,chat,data)=>{validate(event);const p=data===undefined?{}:object(data);if(p.filter!==undefined&&!['all','overview','photo','video','video_only','files','documents','voice','audio','video_note','links'].includes(p.filter)||p.before!==undefined&&(!Number.isSafeInteger(p.before)||p.before<1)||p.limit!==undefined&&(!Number.isSafeInteger(p.limit)||p.limit<1||p.limit>100))throw Error('Некорректный фильтр медиа');return method('listSharedMedia',id(chat),{filter:p.filter,before:p.before,limit:p.limit})});
  handle('nexus:getLocalChatAppearance',async(event,chat)=>{validate(event);return method('getLocalChatAppearance',id(chat))});
  handle('nexus:getChatAppearance',async(event,chat)=>{validate(event);return method('getChatAppearance',id(chat))});
  handle('nexus:setChatAppearance',async(event,chat,data)=>{validate(event);return method('setChatAppearance',id(chat),validateChatAppearance(data))});
  handle('nexus:getProfile',async event=>{validate(event);return method('getProfile')});
  handle('nexus:updateProfile',async(event,data)=>{validate(event);const p=object(data);if(Object.hasOwn(p,'username'))throw Error('Изменение имени пользователя недоступно до безопасной миграции ключей');return method('updateProfile',{displayName:optional(p.displayName,64)||'',bio:optional(p.bio,160)||''})});
  handle('nexus:getAppearance',async event=>{validate(event);return method('getAppearance')});
  handle('nexus:putAppearance',async(event,data)=>{validate(event);const p=object(data);if(JSON.stringify(p).length>65536)throw Error('Тема слишком большая.');return method('putAppearance',{theme_id:text(p.theme_id,48,'theme'),custom_theme:p.custom_theme==null?null:object(p.custom_theme),default_background:text(p.default_background,32,'wallpaper')})});
  handle('nexus:setReaction',async(event,chat,msg,emoji)=>{validate(event);return method('setReaction',id(chat),id(msg),emoji===null?null:text(emoji,32,'emoji'))});
  handle('nexus:deleteMessage',async(event,chat,msg)=>{validate(event);return method('deleteMessage',id(chat),id(msg))});
  handle('nexus:editMessage',async(event,chat,msg,body)=>{validate(event);return method('editMessage',id(chat),id(msg),text(body,16384,'message'))});
  handle('nexus:markChatRead',async(event,chat)=>{validate(event);return method('markChatRead',id(chat))});
  handle('nexus:renameChat',async(event,chat,title)=>{validate(event);return method('renameChat',id(chat),text(title,64,'название группы'))});
  handle('nexus:deleteDirectChat',async(event,chat,payload)=>{validate(event);const p=object(payload);if(p.confirmed!==true)throw Error('Требуется подтверждение удаления');return method('deleteDirectChat',id(chat),true)});
  handle('nexus:updateChat',async(event,chat,data)=>{validate(event);const p=object(data),patch={};if(p.pinned!==undefined)patch.pinned=boolean(p.pinned);if(p.muted_until!==undefined)patch.muted_until=p.muted_until==null?null:text(p.muted_until,64,'muted_until');return method('updateChat',id(chat),patch)});
  handle('nexus:sendAttachment',async(event,chat,data)=>{validate(event);const p=object(data);if(!(p.bytes instanceof Uint8Array)||p.bytes.byteLength<1||p.bytes.byteLength>32*1024*1024)throw Error('Размер файла должен быть до 32 МБ.');if(!['photo','video','voice','video_note','document','audio','sticker'].includes(p.kind))throw Error('Неверный тип файла.');const meta=attachmentMetadata(p);let stickerSelection;if(p.stickerSelection!==undefined){const q=object(p.stickerSelection);if(p.kind!=='sticker')throw Error('Неверный тип вложения');stickerSelection={packId:text(q.packId,64,'packId'),stickerId:text(q.stickerId,96,'stickerId')};}return method('sendAttachment',id(chat),{name:text(p.name,255,'name'),mime:text(p.mime,128,'mime'),kind:p.kind,bytes:p.bytes,caption:optional(p.caption,4000),replyTo:optional(p.replyTo,128),stickerSelection,...meta})});
  handle('nexus:downloadAttachment',async(event,chat,msg)=>{validate(event);return method('downloadAttachment',id(chat),id(msg))});
  handle('nexus:listFeed',async(event,data)=>{validate(event);const p=object(data);if(!['for-you','following','bookmarks'].includes(p.mode)||p.sort&&!['latest','top'].includes(p.sort))throw Error('Некорректный режим ленты.');return method('listFeed',{mode:p.mode,sort:p.sort,cursor:optional(p.cursor,256)})});
  handle('nexus:feedCreatePost',async(event,data)=>{validate(event);const p=object(data);return method('feedCreatePost',{text:optional(p.text,4000)||'',mediaIds:p.mediaIds===undefined?undefined:items(p.mediaIds,10),replyTo:optional(p.replyTo,128),quoteOf:optional(p.quoteOf,128),channelId:optional(p.channelId,128),topics:p.topics===undefined?undefined:items(p.topics,10)})});
  for(const name of ['feedLike','feedBookmark','feedRepost','feedFollow'])handle('nexus:'+name,async(event,post,on)=>{validate(event);return method(name,id(post),boolean(on))});
  handle('nexus:feedComments',async(event,post,before)=>{validate(event);return method('feedComments',id(post),optional(before,256))});
  handle('nexus:feedUpdatePost',async(event,post,body)=>{validate(event);return method('feedUpdatePost',id(post),text(body,16384,'post'))});
  handle('nexus:feedDeletePost',async(event,post)=>{validate(event);return method('feedDeletePost',id(post))});
  handle('nexus:createGroup',async(event,data)=>{validate(event);const p=object(data);return method('createGroup',{title:text(p.title,64,'title'),memberIds:items(p.memberIds,31)})});
  handle('nexus:chatMembers',async(event,chat)=>{validate(event);return method('chatMembers',id(chat))});
  handle('nexus:requestMicrophone',async event=>{validate(event);const status=await core.status();if(!status.authenticated||!status.cryptoReady)return false;microphoneUntil=Date.now()+15000;videoUntil=0;return true;});
  handle('nexus:requestVideoNote',async event=>{validate(event);const s=await core.status();if(!s.authenticated||!s.cryptoReady)return false;videoUntil=Date.now()+15000;microphoneUntil=0;return true});

  const createWindow=()=>{
   window=new BrowserWindow({width:1280,height:840,minWidth:760,minHeight:560,show:false,backgroundColor:'#141a27',title:'Nexus Desktop',icon:path.join(root,'dist','nexus-icon.png'),webPreferences:{preload:path.join(__dirname,'preload.cjs'),contextIsolation:true,nodeIntegration:false,sandbox:true,webSecurity:true,devTools:!app.isPackaged}});
   window.webContents.setWindowOpenHandler(()=>({action:'deny'}));
   window.webContents.on('will-navigate',(e,url)=>{if(url!==allowedUrl)e.preventDefault()});
   window.webContents.on('will-attach-webview', e=>e.preventDefault());
   window.webContents.on('before-input-event',(event,key)=>{
    if(key.type==='keyDown'&&key.control&&!key.shift&&!key.alt&&key.code==='KeyL'&&screenGate.status().enabled){
     event.preventDefault();screenGate.lock()
    }
   });
   window.once('ready-to-show',()=>window.show());
   window.on('closed',()=>{window=null});
   void window.loadFile(page);
  };
  createWindow();app.on('activate',()=>{if(BrowserWindow.getAllWindows().length===0)createWindow()});
 });
 app.on('window-all-closed',()=>{if(process.platform!=='darwin')app.quit()});
}
