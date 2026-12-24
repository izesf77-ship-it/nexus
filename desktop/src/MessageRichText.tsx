import type {ReactNode} from 'react';
import {desktopClient} from './client';
import './message-rich-text.css';
// Deliberately inline-only, bounded parse. No raw HTML, external image embeds
// or network fetches. Explicit clicks are mediated by the main process.
type Piece={kind:'text'|'bold'|'italic'|'strike'|'code'|'link';text:string;url?:string};
function safeUrl(s:string){try{if(s.length>2048||/[\x00-\x20\x7f]/.test(s))return;const u=new URL(s);if(['https:','http:'].includes(u.protocol)&&u.hostname&&!u.username&&!u.password)return u.href}catch{}}
export function parseMessageText(text:string):Piece[]{
 if(text.length>16384)return[{kind:'text',text}];
 const parts:Piece[]=[];let cursor=0;
 const pattern=/\x60([^\x60\n]+)\x60|\*\*([^*\n]+)\*\*|_([^_\n]+)_|~~([^~\n]+)~~|\[([^\]\n]+)\]\(([^\s)]+)\)|<?(https?:\/\/[^\s<>\[\]"]+)>?/gi;
 for(const m of text.matchAll(pattern)){
  const start=m.index!;if(start>cursor)parts.push({kind:'text',text:text.slice(cursor,start)});
  if(m[1])parts.push({kind:'code',text:m[1]});else if(m[2])parts.push({kind:'bold',text:m[2]});else if(m[3])parts.push({kind:'italic',text:m[3]});else if(m[4])parts.push({kind:'strike',text:m[4]});else{
   const candidate=m[6]||m[7];const cleaned=m[7]?candidate.replace(/[.,!?;:)]+$/,''):candidate;const url=safeUrl(cleaned);
   parts.push(url?{kind:'link',text:m[5]||cleaned,url}:{kind:'text',text:m[0]});
   if(url&&m[7]&&cleaned.length<candidate.length)parts.push({kind:'text',text:candidate.slice(cleaned.length)});
  }
  cursor=start+m[0].length;
 }
 if(cursor<text.length)parts.push({kind:'text',text:text.slice(cursor)});
 return parts;
}
export function RichText({text,allowLinks=true}:{text:string;allowLinks?:boolean}){
 return <>{parseMessageText(text).map((part,i):ReactNode=>{
  switch(part.kind){case 'bold':return <strong key={i}>{part.text}</strong>;case 'italic':return <em key={i}>{part.text}</em>;case 'strike':return <s key={i}>{part.text}</s>;case 'code':return <code key={i} className="message-inline-code">{part.text}</code>;case 'link':return allowLinks&&desktopClient?.openMessageLink?<button type="button" className="message-link" key={i} title={part.url} onClick={e=>{e.stopPropagation();void desktopClient?.openMessageLink!(part.url!).catch(()=>{})}}>{part.text}</button>:<span className="message-link-text" key={i}>{part.text}</span>;default:return <span key={i}>{part.text}</span>}
 })}</>;
}
