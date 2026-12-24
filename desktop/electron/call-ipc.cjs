'use strict';
// Dedicated, narrow renderer bridge; no general API fetch or direct MLS key access.
function installCallIPC({ipcMain,validate,method,allowMedia}){
 const text=v=>{if(typeof v!=='string'||! /^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(v))throw Error('Неверный ID звонка');return v;};
 ipcMain.handle('nexus:getCallCapabilities',async e=>{validate(e);return method('getCallCapabilities');});
 ipcMain.handle('nexus:callHistory',async(e,before,limit)=>{validate(e);if(before!=null)text(before);if(limit!==undefined&&(!Number.isSafeInteger(limit)||limit<1||limit>100))throw Error('Неверная страница звонков');return method('callHistory',before,limit);});
 ipcMain.handle('nexus:pollCall',async e=>{validate(e);return method('pollCall');});
 ipcMain.handle('nexus:startCall',async(e,id,kind)=>{validate(e);if(kind!=='audio'&&kind!=='video')throw Error('Неверный тип звонка');return method('startCall',text(id),kind);});
 ipcMain.handle('nexus:controlCall',async(e,id,action)=>{validate(e);if(!['accept','reject','cancel','end'].includes(action))throw Error('Неверное действие');return method('controlCall',text(id),action);});
 ipcMain.handle('nexus:callMediaGrant',async(e,id)=>{validate(e);const grant=await method('callMediaGrant',text(id));allowMedia(grant.kind);return grant;});
}
module.exports={installCallIPC};
