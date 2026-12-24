'use strict';
const {contextBridge,ipcRenderer}=require('electron');
contextBridge.exposeInMainWorld('nexus',Object.freeze({
 status:()=>ipcRenderer.invoke('nexus:status'),
 signIn:({username,recoveryKey})=>ipcRenderer.invoke('nexus:signIn',{username,recoveryKey}),
 signOut:()=>ipcRenderer.invoke('nexus:signOut'),
 listChats:()=>ipcRenderer.invoke('nexus:listChats'),
 messages:chatId=>ipcRenderer.invoke('nexus:messages',chatId),
 sendMessage:(chatId,text)=>ipcRenderer.invoke('nexus:sendMessage',chatId,text),
 searchUsers:query=>ipcRenderer.invoke('nexus:searchUsers',query),
 createDirectChat:id=>ipcRenderer.invoke('nexus:createDirectChat',id),
 markRead:(id,seq)=>ipcRenderer.invoke('nexus:markRead',id,seq),
 listDevices:()=>ipcRenderer.invoke('nexus:listDevices'),
}));
