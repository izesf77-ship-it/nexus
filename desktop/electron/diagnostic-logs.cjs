'use strict';
// In-memory diagnostic metadata only. Never persist, send, inspect error.message,
// stack, response, request args, account identity or URL. Unknown codes collapse.
const AREAS=new Set(['app','auth','api','sync','send','mls','ipc']);
const LEVELS=new Set(['info','warn','error']);
const CODES=new Set([
 'core_unavailable','auth_failed','auth_completed','restore_failed','restore_completed','signout_completed',
 'api_failed','api_access_refresh','api_response_invalid','client_failed','sync_failed','send_failed','mls_failed','mls_unavailable','ipc_failed',
 'network','invalid_credentials','invalid_keypackage','no_keypackage','forbidden','device_error','rate_limited','session_expired',
 'group_bootstrap_pending','direct_reset_conflict','direct_reset_receipt','direct_rekey_pending',
 'group_mismatch','sender_mismatch','roster_mismatch','join_failed','process_failed','replace_failed',
 'call_no_mls','calls_unverified','calls_retirement_failed','call_invalid','call_credentials'
]);
const SUCCESS_CODES=new Set(['auth_completed','restore_completed','signout_completed','api_access_refresh']);
const FALLBACK={app:'core_unavailable',auth:'auth_failed',api:'api_failed',sync:'sync_failed',send:'send_failed',mls:'mls_failed',ipc:'ipc_failed'};
const statusOf=n=>Number.isInteger(n)&&n>=100&&n<=599?n:undefined;
const statuses=new WeakMap();
function markStatus(err,status){if(err&&typeof err==='object'&&statusOf(status)!==undefined)statuses.set(err,status);return err;}
function classify(err,area){
 // Only recognized fixed codes can escape. Ignore accessors and prototypes on
 // an arbitrary thrown object; no stringify, no nested cause, no raw strings.
 let code,status=err&&typeof err==='object'?statuses.get(err):undefined;
 if(err&&typeof err==='object'){
  try{const desc=Object.getOwnPropertyDescriptor(err,'code');if(desc&&'value'in desc&&typeof desc.value==='string'){const value=desc.value;if(CODES.has(value)&&!SUCCESS_CODES.has(value))code=value;else if(/^http_[1-5][0-9]{2}$/.test(value)){status=status??Number(value.slice(5));code='api_failed';}}}catch{}
 }
 return {code:code??FALLBACK[area]??'client_failed',status:statusOf(status)};
}
function createDiagnosticLogs({capacity=200,now=Date.now}={}){
 if(!Number.isInteger(capacity)||capacity<1||capacity>500)throw Error('Invalid diagnostic capacity');
 let entries=[],dropped=0,epoch=0;
 function record(level,area,code,status,expected=epoch){
  if(expected!==epoch||!LEVELS.has(level)||!AREAS.has(area)||!CODES.has(code))return false;
  const at=Number(now());if(!Number.isSafeInteger(at)||at<0)return false;
  const n=statusOf(status);const entry={at,level,area,code,...(n!==undefined?{status:n}:{})};
  if(entries.length===capacity){entries.shift();dropped=Math.min(Number.MAX_SAFE_INTEGER,dropped+1);}
  entries.push(entry);return true;
 }
 function failure(area,error,expected=epoch){const {code,status}=classify(error,area);return record(code==='network'||(status!==undefined&&status<500)?'warn':'error',area,code,status,expected);}
 function clear(){entries=[];dropped=0;epoch++;return true;}
 return Object.freeze({record,failure,snapshot:()=>({entries:entries.map(x=>({...x})),dropped}),clear,generation:()=>epoch});
}
// Install after feature modules so the same wrappers cover IPC and background
// work. A generation token suppresses results from work crossing a clear/logout.
function installLogIPC({ipcMain,validate,logs}){
 ipcMain.handle('nexus:getDiagnosticLogs',async event=>{validate(event);return logs.snapshot()});
 ipcMain.handle('nexus:clearDiagnosticLogs',async event=>{validate(event);return logs.clear()});
}
function install(Core){
 const P=Core.prototype;
 function observe(name,area){const original=P[name];if(typeof original!=='function')return;P[name]=async function(...args){const l=this.logs,e=l.generation();try{return await original.apply(this,args);}catch(error){l.failure(area,error,e);throw error;}};}
 for(const name of ['request','requestBytes'])observe(name,'api');
 for(const name of ['sync','syncUpdates'])observe(name,'sync');
 for(const name of ['sendMessageInternal','sendAttachmentInternal','forwardMessage'])observe(name,'send');
 const reset=P.resetMemory;P.resetMemory=function(...args){if(this.user||this.tokens)this.logs.clear();return reset.apply(this,args);};
 const signIn=P.signInInternal;P.signInInternal=async function(...args){const l=this.logs;if(!this.user)l.clear();try{const result=await signIn.apply(this,args);l.record('info','auth','auth_completed');return result;}catch(error){l.failure('auth',error);throw error;}};
 const signOut=P.signOut;P.signOut=async function(...args){const l=this.logs;try{const result=await signOut.apply(this,args);if(!this.user){l.clear();l.record('info','auth','signout_completed');}return result;}catch(error){l.failure('auth',error);throw error;}};
}
module.exports={createDiagnosticLogs,markStatus,install,installLogIPC};
