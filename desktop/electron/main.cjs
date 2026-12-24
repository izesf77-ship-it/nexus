'use strict';
const {app, BrowserWindow, ipcMain, safeStorage, Menu, session}=require('electron');
const path=require('node:path');
const {createNexusCore}=require('./core.cjs');
const pathToFileURL=require('node:url').pathToFileURL;
const root=path.resolve(__dirname,'..');
const page=path.join(root,'dist','index.html');
const allowedUrl=pathToFileURL(page).href;
let window=null, core=null, microphoneUntil=0;
const executable=process.platform==='win32'?'nexus-desktop-crypto.exe':'nexus-desktop-crypto';
const cryptoPath=app.isPackaged?path.join(process.resourcesPath,'native',executable):path.join(root,'native','target','release',executable);
app.setName('Nexus Desktop');
if(process.platform==='win32')app.setAppUserModelId('ru.zoomix.nexus.desktop');
if(!app.requestSingleInstanceLock()){app.quit();}else{
 app.on('second-instance',()=>{if(window){if(window.isMinimized())window.restore();window.focus()}});
 app.whenReady().then(async()=>{
  Menu.setApplicationMenu(null);
  try {core=await createNexusCore({appDataPath:app.getPath('userData'),safeStorage,cryptoExecutable:cryptoPath});}
  catch {core=Object.freeze({status:async()=>({authenticated:false,cryptoReady:false,notice:'Локальное ядро не удалось запустить.'}),signIn:async()=>{throw Error('Локальное ядро недоступно. Установите полный пакет Nexus Desktop.')},signOut:async()=>{},listChats:async()=>[],messages:async()=>[],searchUsers:async()=>[],listDevices:async()=>[],createDirectChat:async()=>{throw Error('Локальное ядро недоступно.')},markRead:async()=>false,sendMessage:async()=>{throw Error('Безопасная отправка недоступна.')}});}
  session.defaultSession.setPermissionRequestHandler((contents,permission,callback,details)=>callback(Boolean(window&&contents===window.webContents&&contents.getURL()===allowedUrl&&permission==='media'&&Date.now()<microphoneUntil&&details.isMainFrame!==false&&Array.isArray(details.mediaTypes)&&details.mediaTypes.length>0&&details.mediaTypes.every(t=>t==='audio'))));
  session.defaultSession.setPermissionCheckHandler((contents,permission,_origin,details)=>Boolean(window&&contents===window.webContents&&contents.getURL()===allowedUrl&&permission==='media'&&Date.now()<microphoneUntil&&details.isMainFrame!==false&&details.mediaType==='audio'));
  const validate=(event)=>{
   if(!window||event.sender!==window.webContents||event.senderFrame!==window.webContents.mainFrame||event.senderFrame.url!==allowedUrl)throw Error('Запрос отклонён.');
  };
  const text=(value,max,name)=>{if(typeof value!=='string'||value.length>max||!value.trim())throw Error(`Некорректное поле: ${name}`);return value;};
  ipcMain.handle('nexus:status',async event=>{validate(event);return core.status()});
  ipcMain.handle('nexus:signIn',async(event,data)=>{validate(event);if(!data||typeof data!=='object')throw Error('Некорректные данные входа.');return core.signIn({username:text(data.username,32,'username'),recoveryKey:text(data.recoveryKey,256,'recovery key')})});
  ipcMain.handle('nexus:signOut',async event=>{validate(event);await core.signOut()});
  ipcMain.handle('nexus:listChats',async event=>{validate(event);return core.listChats()});
  ipcMain.handle('nexus:messages',async(event,chatId)=>{validate(event);return core.messages(text(chatId,128,'chat ID'))});
  ipcMain.handle('nexus:sendMessage',async(event,chatId,body)=>{validate(event);return core.sendMessage(text(chatId,128,'chat ID'),text(body,16384,'message'))});
  ipcMain.handle('nexus:searchUsers',async(event,query)=>{validate(event);return core.searchUsers(text(query,64,'search'))});
  ipcMain.handle('nexus:createDirectChat',async(event,id)=>{validate(event);return core.createDirectChat(text(id,128,'peer ID'))});
  ipcMain.handle('nexus:markRead',async(event,id,seq)=>{validate(event);if(!Number.isSafeInteger(seq)||seq<1)throw Error('Некорректный номер сообщения.');return core.markRead(text(id,128,'chat ID'),seq)});
  ipcMain.handle('nexus:listDevices',async event=>{validate(event);return core.listDevices()});
  const object=value=>{if(!value||typeof value!=='object'||Array.isArray(value))throw Error('Некорректный запрос.');return value;};
  const optional=(v,max)=>v==null?undefined:typeof v==='string'&&v.length<=max?v:(()=>{throw Error('Некорректное поле.');})();
  const boolean=v=>{if(typeof v!=='boolean')throw Error('Некорректное логическое значение.');return v;};
  const id=v=>text(v,128,'ID');
  const items=(v,limit)=>{if(!Array.isArray(v)||v.length>limit)return (()=>{throw Error('Некорректный список.')})();return v.map(id)};
  const method=async(name,...args)=>{if(typeof core[name]!=='function')throw Error('Эта функция пока не поддерживается ядром.');return core[name](...args);};
  for(const name of ['syncUpdates','registrationConfig','getPendingRegistration','resendRegistration','cancelRegistration','resumeRegistration','getRecoveryPresentation','recoveryStatus'])ipcMain.handle('nexus:'+name,async event=>{validate(event);return method(name)});
  ipcMain.handle('nexus:startRegistration',async(event,data)=>{validate(event);const p=object(data);return method('startRegistration',{username:text(p.username,32,'username'),email:text(p.email,254,'email'),displayName:optional(p.displayName,64)})});
  ipcMain.handle('nexus:verifyRegistration',async(event,code)=>{validate(event);return method('verifyRegistration',text(code,6,'code'))});
  ipcMain.handle('nexus:confirmRecoveryPresentation',async(event,key)=>{validate(event);return method('confirmRecoveryPresentation',text(key,256,'recovery key'))});
  ipcMain.handle('nexus:rotateRecovery',async(event,data)=>{validate(event);const p=object(data);return method('rotateRecovery',{currentKey:text(p.currentKey,256,'recovery key'),confirmed:boolean(p.confirmed)})});
  ipcMain.handle('nexus:revokeDevice',async(event,data)=>{validate(event);const p=object(data);return method('revokeDevice',{deviceId:id(p.deviceId),currentKey:text(p.currentKey,256,'recovery key'),confirmed:boolean(p.confirmed)})});
  ipcMain.handle('nexus:getUserProfile',async(event,uid)=>{validate(event);return method('getUserProfile',id(uid))});
  ipcMain.handle('nexus:getProfile',async event=>{validate(event);return method('getProfile')});
  ipcMain.handle('nexus:updateProfile',async(event,data)=>{validate(event);const p=object(data);if(Object.hasOwn(p,'username'))throw Error('Изменение имени пользователя недоступно до безопасной миграции ключей');return method('updateProfile',{displayName:optional(p.displayName,64)||'',bio:optional(p.bio,160)||''})});
  ipcMain.handle('nexus:getAppearance',async event=>{validate(event);return method('getAppearance')});
  ipcMain.handle('nexus:putAppearance',async(event,data)=>{validate(event);const p=object(data);if(JSON.stringify(p).length>65536)throw Error('Тема слишком большая.');return method('putAppearance',{theme_id:text(p.theme_id,48,'theme'),custom_theme:p.custom_theme==null?null:object(p.custom_theme),default_background:text(p.default_background,32,'wallpaper')})});
  ipcMain.handle('nexus:setReaction',async(event,chat,msg,emoji)=>{validate(event);return method('setReaction',id(chat),id(msg),emoji===null?null:text(emoji,32,'emoji'))});
  ipcMain.handle('nexus:deleteMessage',async(event,chat,msg)=>{validate(event);return method('deleteMessage',id(chat),id(msg))});
  ipcMain.handle('nexus:editMessage',async(event,chat,msg,body)=>{validate(event);return method('editMessage',id(chat),id(msg),text(body,16384,'message'))});
  ipcMain.handle('nexus:updateChat',async(event,chat,data)=>{validate(event);const p=object(data),patch={};if(p.pinned!==undefined)patch.pinned=boolean(p.pinned);if(p.muted_until!==undefined)patch.muted_until=p.muted_until==null?null:text(p.muted_until,64,'muted_until');return method('updateChat',id(chat),patch)});
  ipcMain.handle('nexus:sendAttachment',async(event,chat,data)=>{validate(event);const p=object(data);if(!(p.bytes instanceof Uint8Array)||p.bytes.byteLength<1||p.bytes.byteLength>32*1024*1024)throw Error('Размер файла должен быть до 32 МБ.');if(!['photo','video','voice','video_note','document','audio','sticker'].includes(p.kind))throw Error('Неверный тип файла.');const meta={};for(const k of ['duration','width','height'])if(p[k]!==undefined){if(typeof p[k]!=='number'||!Number.isFinite(p[k])||p[k]<=0)throw Error('Некорректные метаданные.');meta[k]=p[k]}return method('sendAttachment',id(chat),{name:text(p.name,255,'name'),mime:text(p.mime,128,'mime'),kind:p.kind,bytes:p.bytes,caption:optional(p.caption,4000),...meta})});
  ipcMain.handle('nexus:downloadAttachment',async(event,chat,msg)=>{validate(event);return method('downloadAttachment',id(chat),id(msg))});
  ipcMain.handle('nexus:listFeed',async(event,data)=>{validate(event);const p=object(data);if(!['for-you','following','bookmarks'].includes(p.mode)||p.sort&&!['latest','top'].includes(p.sort))throw Error('Некорректный режим ленты.');return method('listFeed',{mode:p.mode,sort:p.sort,cursor:optional(p.cursor,256)})});
  ipcMain.handle('nexus:feedCreatePost',async(event,data)=>{validate(event);const p=object(data);return method('feedCreatePost',{text:text(p.text,16384,'post'),replyTo:optional(p.replyTo,128),quoteOf:optional(p.quoteOf,128),channelId:optional(p.channelId,128),topics:p.topics===undefined?undefined:items(p.topics,10)})});
  for(const name of ['feedLike','feedBookmark','feedRepost','feedFollow'])ipcMain.handle('nexus:'+name,async(event,post,on)=>{validate(event);return method(name,id(post),boolean(on))});
  ipcMain.handle('nexus:feedComments',async(event,post,before)=>{validate(event);return method('feedComments',id(post),optional(before,256))});
  ipcMain.handle('nexus:feedUpdatePost',async(event,post,body)=>{validate(event);return method('feedUpdatePost',id(post),text(body,16384,'post'))});
  ipcMain.handle('nexus:feedDeletePost',async(event,post)=>{validate(event);return method('feedDeletePost',id(post))});
  ipcMain.handle('nexus:createGroup',async(event,data)=>{validate(event);const p=object(data);return method('createGroup',{title:text(p.title,64,'title'),memberIds:items(p.memberIds,31)})});
  ipcMain.handle('nexus:chatMembers',async(event,chat)=>{validate(event);return method('chatMembers',id(chat))});
  ipcMain.handle('nexus:requestMicrophone',async event=>{validate(event);const status=await core.status();if(!status.authenticated||!status.cryptoReady)return false;microphoneUntil=Date.now()+15000;return true;});

  const createWindow=()=>{
   window=new BrowserWindow({width:1280,height:840,minWidth:760,minHeight:560,show:false,backgroundColor:'#141a27',title:'Nexus Desktop',icon:path.join(root,'dist','nexus-icon.png'),webPreferences:{preload:path.join(__dirname,'preload.cjs'),contextIsolation:true,nodeIntegration:false,sandbox:true,webSecurity:true,devTools:!app.isPackaged}});
   window.webContents.setWindowOpenHandler(()=>({action:'deny'}));
   window.webContents.on('will-navigate',(e,url)=>{if(url!==allowedUrl)e.preventDefault()});
   window.webContents.on('will-attach-webview', e=>e.preventDefault());
   window.once('ready-to-show',()=>window.show());
   window.on('closed',()=>{window=null});
   void window.loadFile(page);
  };
  createWindow();app.on('activate',()=>{if(BrowserWindow.getAllWindows().length===0)createWindow()});
 });
 app.on('window-all-closed',()=>{if(process.platform!=='darwin')app.quit()});
}
