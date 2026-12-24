'use strict';
const {app, BrowserWindow, ipcMain, safeStorage, Menu, session}=require('electron');
const path=require('node:path');
const {createNexusCore}=require('./core.cjs');
const pathToFileURL=require('node:url').pathToFileURL;
const root=path.resolve(__dirname,'..');
const page=path.join(root,'dist','index.html');
const allowedUrl=pathToFileURL(page).href;
let window=null, core=null;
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
  session.defaultSession.setPermissionRequestHandler((_contents,_permission,callback)=>callback(false));
  session.defaultSession.setPermissionCheckHandler(()=>false);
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
