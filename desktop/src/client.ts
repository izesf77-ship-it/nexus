export type Appearance={theme_id:string;custom_theme?:object|null;default_background:string};
export type User = {id:string;username:string;displayName?: string};
export type Session = {authenticated:boolean;user?:User|null;cryptoReady:boolean;notice?:string};
export type Chat = {id:string;title:string;kind:string;unread:number;lastText?:string;lastAt?:string;canSend?:boolean};
export type Message = {id:string;chatId:string;senderId:string;senderName?:string;text:string;createdAt:string;mine:boolean;status:'sent'|'encrypted';seq?:number;};
export type NexusClient = {
  status():Promise<Session>;
  signIn(payload:{username:string;recoveryKey:string}):Promise<Session>;
  signOut():Promise<void>;
  listChats():Promise<Chat[]>;
  messages(chatId:string):Promise<Message[]>;
  sendMessage(chatId:string,text:string):Promise<Message>;
  searchUsers(query:string):Promise<User[]>;
  createDirectChat(peerId:string):Promise<Chat>;
  markRead(chatId:string,seq:number):Promise<boolean>;
  getAppearance?():Promise<{appearance:Appearance|null}>;
  putAppearance?(p:Appearance):Promise<void>;
  listDevices():Promise<{id:string;name:string;platform:string;revoked:boolean;current:boolean}[]>;
};
declare global {interface Window {nexus?: NexusClient;}}
export const desktopClient = window.nexus;
