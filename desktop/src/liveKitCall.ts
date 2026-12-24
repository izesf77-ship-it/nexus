import {Room,RoomEvent,ExternalE2EEKeyProvider,type RemoteTrack,type RemoteTrackPublication,type RemoteParticipant} from 'livekit-client';
import E2EEWorker from 'livekit-client/e2ee-worker?worker';
import type {CallMediaGrant} from './callTypes';
const URL='wss://nexus.valhalla.zoomix-one.ru/livekit';
/** A per-call SDK instance. Never start devices without a checked grant from
 * main; never subscribe to a different participant or an unencrypted track.
 * If network/SDK/E2EE fails, synchronously stop local tracks then disconnect.
 * Reconnect and epoch rotation require a new grant; no automatic downgrade.
 */
export class LiveKitCall {
 private room?:Room;private worker?:Worker;private generation=0;private nodes=new Set<HTMLMediaElement>();
 constructor(private mount:HTMLElement,private failed:()=>void){}
 async connect(g:CallMediaGrant){
  // The key comes from verified MLS exporter comparison, not from server or
  // an untrusted received envelope. Clear the serialized copy immediately.
  if(g.url!==URL||! /^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(g.peerDevice)||g.peerDevice===g.identity||! /^[0-9a-f]{64}$/.test(g.key)||Date.parse(g.expiresAt)<=Date.now())throw Error('Медиасессия недействительна');
  await this.stop();const gen=++this.generation;
  const bytes=new Uint8Array(32);for(let i=0;i<32;i++)bytes[i]=parseInt(g.key.slice(i*2,i*2+2),16);g.key='';
  const token=g.token;g.token='';
  try{
   const provider=new ExternalE2EEKeyProvider();try{await provider.setKey(bytes.buffer);}finally{bytes.fill(0);}
   this.worker=new E2EEWorker();const room=new Room({encryption:{keyProvider:provider,worker:this.worker}});this.room=room;
   let enabled=false;
   const bad=()=>{if(gen===this.generation){void this.stop();this.failed();}};
   room.on(RoomEvent.EncryptionError,bad);
   room.on(RoomEvent.Reconnecting,bad);room.on(RoomEvent.SignalReconnecting,bad);room.on(RoomEvent.Disconnected,bad);
   room.on(RoomEvent.ParticipantEncryptionStatusChanged,(on,p)=>{if(p?.identity===g.identity){enabled=on;if(!on&&room.localParticipant.trackPublications.size>0)bad();}else if(p?.identity===g.peerDevice&&!on)bad();});
   const subscribe=(publication:RemoteTrackPublication,p:RemoteParticipant)=>{
    if(p.identity===g.peerDevice&&publication.isEncrypted)publication.setSubscribed(true);
    else if(p.identity===g.peerDevice)bad();
   };
   room.on(RoomEvent.TrackPublished,subscribe);
   room.on(RoomEvent.TrackSubscribed,(track:RemoteTrack,pub:RemoteTrackPublication,p:RemoteParticipant)=>{
    if(gen!==this.generation||p.identity!==g.peerDevice||!pub.isEncrypted||!enabled){pub.setSubscribed(false);return;}
    const node=track.attach();this.nodes.add(node);this.mount.append(node);
   });
   room.on(RoomEvent.TrackUnsubscribed,track=>{for(const element of track.detach()){element.remove();this.nodes.delete(element);}});
   await room.connect(g.url,token,{autoSubscribe:false});
   if(gen!==this.generation||room.localParticipant.identity!==g.identity||room.name!==g.room)throw Error('Идентификатор медиасессии не совпал');
   await room.setE2EEEnabled(true);
   // SDK acknowledgement is mandatory. Some native/JS combinations do not
   // expose it before publication; those combinations remain fail closed.
   const deadline=Date.now()+5000;while(!enabled&&Date.now()<deadline){if(gen!==this.generation)throw Error('Звонок завершён');await new Promise(r=>setTimeout(r,50));}
   if(!enabled||!room.isE2EEEnabled||gen!==this.generation)throw Error('SDK не подтвердил шифрование');
   for(const p of room.remoteParticipants.values())for(const publication of p.trackPublications.values())subscribe(publication,p);
   await room.localParticipant.setMicrophoneEnabled(true);
   if(gen!==this.generation||!room.isE2EEEnabled)throw Error('Шифрование отключено');
   if(g.kind==='video')await room.localParticipant.setCameraEnabled(true);
   if(gen!==this.generation||!room.isE2EEEnabled||Array.from(room.localParticipant.trackPublications.values()).some(p=>!p.isEncrypted))throw Error('Медиапоток не защищён');
  }catch{await this.stop();throw Error('Не удалось подтвердить защищённую медиасессию');}finally{bytes.fill(0);}
 }
 async setMuted(muted:boolean){const r=this.room;if(!r||!r.isE2EEEnabled)throw Error('Нет подтверждённой медиасессии');await r.localParticipant.setMicrophoneEnabled(!muted);}
 async stop(){
  ++this.generation;const room=this.room;this.room=undefined;const worker=this.worker;this.worker=undefined;
  if(room){for(const p of room.localParticipant.trackPublications.values())p.track?.stop();}
  for(const n of this.nodes){n.pause();n.srcObject=null;n.remove();}this.nodes.clear();
  try{await room?.disconnect(true);}finally{worker?.terminate();}
 }
}
