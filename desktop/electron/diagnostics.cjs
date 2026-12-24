'use strict';
// Do not inspect environment variables, paths, network sessions or logs. Only
// these bounded local facts are exposed, not raw runtime/user/device details.
function snapshot({version,packaged,platform,arch,versions,secureStorage,sidecarPresent,protocolRegistered}){
 const safeVersion=v=>typeof v==='string'&&v.length<=80&&/^[0-9A-Za-z.+_-]+$/.test(v)?v:null;
 const boolean=v=>typeof v==='boolean'?v:null;
 return {schema:2,client:'Nexus Desktop',version:safeVersion(version),packaged:boolean(packaged),
 platform:['win32','darwin','linux'].includes(platform)?platform:'other',architecture:['x64','arm64','ia32','arm'].includes(arch)?arch:'other',
 runtime:{electron:safeVersion(versions?.electron),chromium:safeVersion(versions?.chrome),node:safeVersion(versions?.node)},
 secureStorage:boolean(secureStorage),sidecarPresent:boolean(sidecarPresent),protocolRegistered:boolean(protocolRegistered)}
}
function safeBool(fn){try{const v=fn();return typeof v==='boolean'?v:null}catch{return null}}
function getLocalDiagnostics({app,safeStorage,sidecarExists}){
 return snapshot({version:app.getVersion(),packaged:app.isPackaged,platform:process.platform,arch:process.arch,versions:process.versions,
 secureStorage:safeBool(()=>safeStorage.isEncryptionAvailable()&&safeStorage.getSelectedStorageBackend?.()!=='basic_text'),
 sidecarPresent:safeBool(sidecarExists),protocolRegistered:safeBool(()=>app.isDefaultProtocolClient('nexus'))});
}
module.exports={snapshot,getLocalDiagnostics};
