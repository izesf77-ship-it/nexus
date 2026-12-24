import { themeData,wallpaperData } from './themeData';
import type {CSSProperties} from 'react';
export const themeCategories={minimal:'Минимализм',light:'Светлые',dark:'Тёмные',amoled:'AMOLED',gradient:'Градиенты',glass:'Стекло',premium:'Премиум'} as const;
export type ThemeCategory=keyof typeof themeCategories;
export type ThemeTone={background:number;surface:number;accent:number;bubbleIn:number;bubbleOut:number;bubbleOutEnd:number;text:number};
export type NexusTheme={format:'nexus.theme';version:1;id:string;name:string;author:string;summary:string;category:ThemeCategory;light:ThemeTone;dark:ThemeTone;bubble:{radius:number;gradient:boolean;glass:boolean;opacity:number};typeface:'system'|'rounded'|'serif';wallpaper:string};
export type Wallpaper={id:string;title:string;light:readonly number[];dark:readonly number[];pattern:'none'|'waves'|'grid'|'dots'|'lines'|'contours';isDark:boolean};
// Local seasonal preset: the schema and wallpaper ID are compatible with mobile
// theme import/export, but automatic account sync does not advertise an unknown
// built-in ID to mobile clients. All original themes remain intact.
export const WINTER_THEME_ID='nexus-new-year';
export const winterTheme:NexusTheme={format:'nexus.theme',version:1,id:WINTER_THEME_ID,name:'Новогодняя сказка',author:'NEXUS',summary:'Зимнее сияние, еловые ветви, мягкие блики и золотые огоньки.',category:'premium',
 light:{background:0xE8F4F3,surface:0xF8FCFC,accent:0x136D68,bubbleIn:0xFFFFFF,bubbleOut:0x0E665F,bubbleOutEnd:0x1F7069,text:0x102E37},
 dark:{background:0x071922,surface:0x122E35,accent:0x69D7CC,bubbleIn:0x183543,bubbleOut:0x1A514D,bubbleOutEnd:0x24524F,text:0xF0F8F8},
 bubble:{radius:20,gradient:true,glass:false,opacity:1},typeface:'system',wallpaper:'snow'};
export const builtInThemes:readonly NexusTheme[]=[...themeData,winterTheme];
// Older desktop installs never stored an active-theme key until the user made
// a selection. Leave every deliberate stored preference untouched, including a
// manually selected old Desktop default and independently picked wallpaper/accent.
export function initialThemeId(storage?:Pick<Storage,'getItem'>){
 try{const p=storage??localStorage;return p.getItem('nexus-active-theme')||((p.getItem('nexus-wallpaper')!==null||p.getItem('nexus-accent')!==null)?'desktop':WINTER_THEME_ID)}catch{return WINTER_THEME_ID}
}
export function initialWallpaper(storage?:Pick<Storage,'getItem'>){
 try{const p=storage??localStorage;return p.getItem('nexus-wallpaper')||(initialThemeId(p)===WINTER_THEME_ID?winterTheme.wallpaper:'nexus')}catch{return winterTheme.wallpaper}
}
export const wallpapers:readonly Wallpaper[]=wallpaperData;
export const toneFields=['background','surface','accent','bubbleIn','bubbleOut','bubbleOutEnd','text'] as const;
export const toneLabels:Record<keyof ThemeTone,string>={background:'Фон',surface:'Поверхность',accent:'Акцент',bubbleIn:'Входящие',bubbleOut:'Исходящие',bubbleOutEnd:'Конец градиента',text:'Текст'};
export const color=(n:number)=>'#'+n.toString(16).padStart(6,'0');
const rgb=(n:number)=>[(n>>16)&255,(n>>8)&255,n&255];
export function mix(a:number,b:number,t:number){const x=rgb(a),y=rgb(b),k=Math.max(0,Math.min(1,t));return x.map((v,i)=>Math.round(v+(y[i]-v)*k)).reduce((n,v)=>(n<<8)|v,0);}
export function luminance(n:number){return rgb(n).map(v=>{const c=v/255;return c<=.03928?c/12.92:Math.pow((c+.055)/1.055,2.4)}).reduce((r,v,i)=>r+v*[.2126,.7152,.0722][i],0);}
// Black/white contrast crossover: choose the larger WCAG relative luminance ratio.
export const readable=(n:number)=>luminance(n)>.179?'#000000':'#ffffff';
export function themeVariables(t:NexusTheme,dark:boolean,wallpaper?:string):CSSProperties{
 const p=dark?t.dark:t.light,w=wallpapers.find(x=>x.id===(wallpaper||t.wallpaper))||wallpapers[0],backs=dark?w.dark:w.light;
 const base=`linear-gradient(145deg, ${backs.map(color).join(',')})`;const ink=dark?'rgba(255,255,255,.035)':'rgba(55,70,100,.07)';
 const patterns:Record<Wallpaper['pattern'],string>={none:'',waves:`repeating-radial-gradient(ellipse at 18% 0%, transparent 0 42px,${ink} 43px 44px,transparent 45px 70px),`,grid:`linear-gradient(90deg,${ink} 1px,transparent 1px),linear-gradient(${ink} 1px,transparent 1px),`,dots:`radial-gradient(${ink} 1.5px,transparent 2.4px),`,lines:`repeating-linear-gradient(45deg,transparent 0 18px,${ink} 19px 20px),`,contours:`repeating-radial-gradient(ellipse at 70% 12%,transparent 0 40px,${ink} 41px 43px,transparent 44px 68px),`};
 const size=w.pattern==='grid'?'36px 36px,36px 36px,auto':w.pattern==='dots'?'24px 24px,auto':'auto';
 const bubble=t.bubble.gradient?`linear-gradient(135deg,${color(p.bubbleOut)},${color(p.bubbleOutEnd)})`:color(p.bubbleOut);
 return {'--accent':color(p.accent),'--textOnAccent':readable(p.accent),'--text':color(p.text),'--subtle':color(mix(p.text,p.background,t.id===WINTER_THEME_ID?.20:.42)),'--faint':color(mix(p.text,p.background,t.id===WINTER_THEME_ID?.27:.64)),'--surface':color(p.surface),'--rail':color(mix(p.background,0,dark?.45:.05)),'--sidebar':color(p.surface),'--canvas':color(mix(p.background,p.surface,dark?.5:.35)),'--field':color(mix(p.surface,dark?0xffffff:p.text,dark?.07:.06)),'--hover':color(mix(p.surface,dark?0xffffff:p.text,dark?.09:.075)),'--selected':`color-mix(in srgb,${color(p.accent)} 17%,${color(p.surface)})`,'--line':`color-mix(in srgb,${color(p.text)} 10%,transparent)`,'--bubble':t.bubble.glass?`color-mix(in srgb,${color(p.bubbleIn)} ${Math.round(t.bubble.opacity*100)}%,transparent)`:color(p.bubbleIn),'--bubbleOutTheme':bubble,'--bubbleOutText':readable(mix(p.bubbleOut,p.bubbleOutEnd,.5)),'--bubbleRadius':`${t.bubble.radius}px`,'--wallpaperPattern':patterns[w.pattern]+base,'--wallpaperSize':size,'--bubbleBlur':t.bubble.glass?'blur(9px)':'none','--typeface':t.typeface==='serif'?"Georgia,'Times New Roman',serif":t.typeface==='rounded'?"'Segoe UI Variable',ui-rounded,system-ui,sans-serif":"'Segoe UI',system-ui,sans-serif"} as CSSProperties;
}
const safeColor=(n:unknown):n is number=>Number.isInteger(n)&&typeof n==='number'&&n>=0&&n<=0xffffff;
const tone=(v:unknown):ThemeTone=>{if(!v||typeof v!=='object')throw Error('Палитра отсутствует');const o=v as Record<string,unknown>;const result={} as ThemeTone;for(const k of toneFields){if(!safeColor(o[k]))throw Error('Неверный цвет: '+toneLabels[k]);result[k]=o[k] as number}return result;};
export function validateTheme(input:unknown):NexusTheme{
 if(!input||typeof input!=='object')throw Error('Некорректный файл темы');const v=input as Record<string,unknown>;
 const str=(k:string,max:number,min=0)=>{if(typeof v[k]!=='string'||(v[k] as string).length>max||(v[k] as string).trim().length<min)throw Error('Неверное поле: '+k);return v[k] as string};
 if(v.format!=='nexus.theme'||v.version!==1)throw Error('Формат должен быть nexus.theme v1');const id=str('id',48,1);if(!/^[a-z0-9][a-z0-9._-]*$/.test(id))throw Error('Неверный идентификатор темы');const category=str('category',20,1) as ThemeCategory;if(!Object.hasOwn(themeCategories,category))throw Error('Неверная категория');const typeface=str('typeface',10,1) as NexusTheme['typeface'];if(!['system','rounded','serif'].includes(typeface))throw Error('Неверный шрифт');const wallpaper=str('wallpaper',32,1);if(!wallpapers.some(w=>w.id===wallpaper))throw Error('Неизвестные обои');if(!v.bubble||typeof v.bubble!=='object')throw Error('Формат пузырей отсутствует');const b=v.bubble as Record<string,unknown>;if(typeof b.radius!=='number'||!Number.isFinite(b.radius)||b.radius<4||b.radius>30||typeof b.opacity!=='number'||!Number.isFinite(b.opacity)||b.opacity<.3||b.opacity>1||typeof b.gradient!=='boolean'||typeof b.glass!=='boolean')throw Error('Неверные параметры пузырей');
 return {format:'nexus.theme',version:1,id,name:str('name',40,1).trim(),author:str('author',40),summary:str('summary',200),category,light:tone(v.light),dark:tone(v.dark),bubble:{radius:b.radius,gradient:b.gradient,glass:b.glass,opacity:b.opacity},typeface,wallpaper};
}
export async function importTheme(file:File){if(file.size>64*1024)throw Error('Файл темы слишком большой (максимум 64 КБ)');let parsed:unknown;try{parsed=JSON.parse(await file.text())}catch{throw Error('Файл не является JSON-темой Nexus')};return validateTheme(parsed)}
export function exportTheme(theme:NexusTheme){const safe=validateTheme(theme),url=URL.createObjectURL(new Blob([JSON.stringify(safe,null,2)],{type:'application/json'}));const a=document.createElement('a');a.href=url;a.download=safe.name.replace(/[^\p{L}\p{N}\s._-]/gu,'-').trim()+'.nexustheme';document.body.appendChild(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),2000)}
export function customTheme(theme:NexusTheme,name='Моя тема'):NexusTheme{return {...structuredClone(theme),id:'custom-'+crypto.randomUUID().slice(0,16),name,author:'Вы',summary:''};}
export function loadThemes():NexusTheme[]{try{const data=localStorage.getItem('nexus-custom-themes');if(!data)return [];const v=JSON.parse(data);if(!Array.isArray(v))return [];return v.slice(0,30).flatMap(t=>{try{const q=validateTheme(t);return builtInThemes.some(x=>x.id===q.id)?[]:[q]}catch{return []}})}catch{return []}}
export function saveThemes(themes:NexusTheme[]){try{localStorage.setItem('nexus-custom-themes',JSON.stringify(themes.slice(0,30)))}catch{/* cosmetic */}}
// Compatible with iOS NXThemeStore.shareLink: compact UTF-8 JSON, unpadded
// base64url. No remote resource, navigation, scripting or URL fetch.
export function themeShareLink(theme:NexusTheme){const safe=validateTheme(theme),bytes=new TextEncoder().encode(JSON.stringify(safe));if(bytes.length>64*1024)throw Error('Тема слишком большая');let raw='';for(const b of bytes)raw+=String.fromCharCode(b);return 'nexus://theme/'+btoa(raw).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'')}
export function themeFromLink(link:string){const s=link.trim(),match=/^nexus:\/\/theme\/([A-Za-z0-9_-]+)$/i.exec(s);if(!match||match[1].length>Math.ceil(64*1024*4/3)||match[1].length%4===1)throw Error('Неверная или слишком большая ссылка темы Nexus');try{let encoded=match[1].replace(/-/g,'+').replace(/_/g,'/');encoded+='='.repeat((4-encoded.length%4)%4);const bytes=Uint8Array.from(atob(encoded),c=>c.charCodeAt(0));if(bytes.length>64*1024)throw Error('Тема слишком большая');return validateTheme(JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(bytes)))}catch(e){throw Error('Ссылка не содержит корректную тему Nexus: '+(e instanceof Error?e.message:String(e)))}}
