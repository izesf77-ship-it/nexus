import type {Chat,Message,Session} from './client';
export const demoSession:Session={authenticated:true,cryptoReady:false,user:{id:'demo-me',username:'preview',displayName:'Гость Nexus'}};
const ts=(h:number,m:number,d=0)=>{const a=new Date();a.setDate(a.getDate()+d);a.setHours(h,m,0,0);return a.toISOString();};
export const demoChats:Chat[]=[
{id:'team',title:'Nexus Team',kind:'group',unread:2,lastText:'Анна: Отлично, увидимся завтра!',lastAt:ts(16,42),canSend:false},
{id:'anna',title:'Анна Волкова',kind:'direct',unread:1,lastText:'Привет! Ты на связи?',lastAt:ts(16,35),canSend:false},
{id:'work',title:'Рабочая группа',kind:'group',unread:0,lastText:'Дмитрий: Отправил материалы',lastAt:ts(15,18),canSend:false},
{id:'saved',title:'Избранное',kind:'saved',unread:0,lastText:'Заметки и идеи',lastAt:ts(14,8),canSend:false},
{id:'alex',title:'Алексей',kind:'direct',unread:0,lastText:'Спасибо, договорились.',lastAt:ts(12,10),canSend:false},
{id:'design',title:'Дизайн • обсуждения',kind:'group',unread:5,lastText:'Новые идеи для интерфейса',lastAt:ts(10,11),canSend:false},
{id:'maria',title:'Мария',kind:'direct',unread:0,lastText:'Увидимся в выходные 👋',lastAt:ts(19,5,-1),canSend:false},
{id:'nexus',title:'Nexus',kind:'system',unread:0,lastText:'Приветствуем в демо Nexus Desktop',lastAt:ts(10,0,-1),canSend:false},
];
function msg(id:string,chatId:string,senderName:string,text:string,h:number,m:number,mine=false,day=0):Message{return {id,chatId,senderId:mine?'demo-me':'demo-'+senderName,senderName,text,createdAt:ts(h,m,day),mine,status:'sent'};}
export const demoHistory:Record<string,Message[]>={team:[
msg('t1','team','Дмитрий','Всем привет! Как вам новый дизайн?',15,20),msg('t2','team','Гость Nexus','Мне нравится. Особенно удобная лента чатов и поиск.',15,24,true),msg('t3','team','Анна','Согласна! Давайте сделаем общение ещё удобнее.',15,27),msg('t4','team','Дмитрий','Встречаемся завтра в 11:00, обсудим детали.',16,36),msg('t5','team','Гость Nexus','Договорились ✨',16,40,true),msg('t6','team','Анна','Отлично, увидимся завтра!',16,42)],
anna:[msg('a1','anna','Анна','Привет! Ты на связи?',16,35)],work:[msg('w1','work','Дмитрий','Отправил материалы. Посмотрим на встрече.',15,18)],saved:[msg('s1','saved','Гость Nexus','Заметки и идеи',14,8,true)],alex:[msg('x1','alex','Алексей','Спасибо, договорились.',12,10)],design:[msg('d1','design','Дмитрий','Новые идеи для интерфейса',10,11)],maria:[msg('m1','maria','Мария','Увидимся в выходные 👋',19,5,false,-1)],nexus:[msg('n1','nexus','Демо Nexus','Это локальный демонстрационный режим. Сообщения вымышлены, не зашифрованы и не отправляются на сервер.',10,0,false,-1)]};
