export type CallKind='audio'|'video';
export type CallStatus='ringing'|'active'|'ended'|'missed'|'declined'|'busy'|'failed';
export type CallRecord={id:string;chatId:string;initiatorId:string;kind:CallKind;status:CallStatus;startedAt:string;answeredAt?:string;endedAt?:string;ringExpiresAt?:string;endReason?:string;incoming:boolean;peer?:{id:string;title:string}};
export type CallCapabilities={enabled:boolean;reason?:string};
export type CallSnapshot={call:CallRecord|null;stage:'idle'|'incoming'|'outgoing'|'other-device'|'handshake'|'secured'|'terminal';issue:string;mediaEpoch?:number;capability:CallCapabilities};
export type CallMediaGrant={url:string;token:string;room:string;identity:string;expiresAt:string;epoch:number;key:string;kind:CallKind;peerDevice:string};
export type CallBridge={
 getCallCapabilities?():Promise<CallCapabilities>;
 callHistory?(before?:string,limit?:number):Promise<{calls:CallRecord[];hasMore:boolean}>;
 pollCall?():Promise<CallSnapshot>;
 startCall?(chatId:string,kind:CallKind):Promise<CallSnapshot>;
 controlCall?(id:string,action:'accept'|'reject'|'cancel'|'end'):Promise<CallSnapshot>;
 callMediaGrant?(id:string):Promise<CallMediaGrant>;
};
