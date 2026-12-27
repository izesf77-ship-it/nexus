'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {install:installFeatures}=require('../electron/features.cjs');
const {install:installSettings}=require('../electron/local-settings.cjs');
const {validateChatAppearance}=require('../electron/chat-appearance.cjs');
const {createPlatform}=require('../electron/platform.cjs');
const C_ID='01J8Z9K3M4N5P6Q7R8S9T0V1W4',U_ID='01J8Z9K3M4N5P6Q7R8S9T0V1W5',code='AbCd0123456789_-AbCd0123456789_-';
assert.equal(code.length,32);
const id=v=>{if(typeof v!=='string'||!/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(v))throw Error('id');return v;};
const fault=t=>Error(t);
class Core {
 constructor(){this.user={id:U_ID};this.calls=[];this.owner=true;this.data=new Map();this.storage={load:async k=>this.data.get(k)??null,write:async(k,v)=>{this.data.set(k,v)}};}
 serial(f){return f()} async restore(){}
 async request(method,path,body){this.calls.push([method,path,body]);const view={id:C_ID,handle:'private',title:'Закрытый',private:true,is_owner:this.owner,is_following:true};if(path==='/v1/feed/my-channels')return [view];if(path.endsWith('/invite'))return method==='POST'?{code}:null;if(path==='/v1/feed/channel-invites/join')return view;if(path==='/v1/feed/channels/'+C_ID)return view;throw Error('unexpected route')};
}
installFeatures(Core,{id,fault,crypto:require('node:crypto')});
installSettings(Core,{id,fault});
test('private channel invite is one-time code, owner-only verification, revoke, join and My Channels',async()=>{
 const c=new Core();
 assert.equal((await c.feedMyChannels())[0].id,C_ID);
 assert.deepEqual(await c.feedCreateChannelInvite(C_ID),{code});
 assert.equal(await c.feedRevokeChannelInvite(C_ID),true);
 assert.equal((await c.feedJoinChannel(code)).isFollowing,true);
 assert.deepEqual(c.calls.map(x=>x.slice(0,2)),[['GET','/v1/feed/my-channels'],['GET','/v1/feed/channels/'+C_ID],['POST','/v1/feed/channels/'+C_ID+'/invite'],['GET','/v1/feed/channels/'+C_ID],['DELETE','/v1/feed/channels/'+C_ID+'/invite'],['POST','/v1/feed/channel-invites/join']]);
 assert.deepEqual(c.calls.at(-1)[2],{code});
 await assert.rejects(c.feedJoinChannel('https://untrusted'),/Неверный код/);
 c.owner=false;
 await assert.rejects(c.feedCreateChannelInvite(C_ID),/владелец/);
 assert.equal(c.calls.at(-1)[0],'GET');
});
test('notification sound is opt-in, per-account, old enabled-only callers preserve it',async()=>{
 const c=new Core();assert.deepEqual(await c.getNotificationSettings(),{enabled:false});
 assert.deepEqual(await c.setNotificationSettings({enabled:true,sound:true}),{enabled:true,sound:true});
 assert.deepEqual(await c.setNotificationSettings({enabled:false}),{enabled:false,sound:true});
 await assert.rejects(c.setNotificationSettings({enabled:true,sound:'yes'}),/Некорректная/);
 const options=[];class Notification{static isSupported(){return true}constructor(x){options.push(x)}show(){}}
 const w={isFocused:()=>false,isDestroyed:()=>false},p=createPlatform({getWindow:()=>w,Notification});
 assert.equal(p.notify([{chatId:C_ID,messageId:U_ID,seq:1}],true),true);
 assert.deepEqual(options,[{title:'Nexus',body:'Новое сообщение',silent:false}]);
});
test('wallpaper appearance rejects wrong MIME, alternate preset, missing JPEG dimensions and oversized photo',()=>{
 const base={presetId:null,dim:.2,incoming:null,outgoing:null,outgoingEnd:null};
 assert.throws(()=>validateChatAppearance({...base,photo:'data:image/svg+xml;base64,AAAA'}),/фото/);
 assert.throws(()=>validateChatAppearance({...base,photo:'data:image/jpeg;base64,/9j/2Q=='}),/фото/);
 assert.throws(()=>validateChatAppearance({...base,photo:'data:image/jpeg;base64,/9j/'+ 'a'.repeat(410000)}),/фото/);
 assert.deepEqual(validateChatAppearance(base),base);
 const photo='data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFxQYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMoGhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCj/wAARCAAMABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDyqiiivpTxD//Z';
 assert.deepEqual(validateChatAppearance({...base,photo}),{...base,photo});
 assert.throws(()=>validateChatAppearance({...base,presetId:'sky',photo}),/фото/);
});

test('notification opens a verified target only under the original account and device',()=>{
 let clicked, focused=0;
 const opened=[],core={user:{id:U_ID},device:{id:'device-one'}};
 class Notice{
  static isSupported(){return true}
  on(name,callback){if(name==='click')clicked=callback}
  show(){}
 }
 const platform=createPlatform({
  getCore:()=>core,Notification:Notice,getWindow:()=>({focus:()=>focused++}),
  openMessage:target=>opened.push(target)
 });
 assert.equal(platform.notify([{chatId:C_ID,messageId:U_ID,seq:7,text:'private'}]),true);
 clicked();
 assert.deepEqual(opened,[{owner:U_ID,chatId:C_ID,messageId:U_ID}]);
 core.user=null;clicked();
 core.user={id:C_ID};clicked();
 core.user={id:U_ID};core.device={id:'device-two'};clicked();
 assert.equal(focused,4);
 assert.equal(opened.length,1);
});
