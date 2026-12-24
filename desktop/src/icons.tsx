import type {SVGProps} from 'react';
import {boldGlyphs,filledGlyphs,type Glyph} from './phosphorGlyphs';

function lookup(glyphs:Readonly<Record<string,Glyph>>,name:string):Glyph|undefined {
  return Object.hasOwn(glyphs,name)?glyphs[name]:undefined;
}

/** All interaction glyphs are the bundled Phosphor Icons pack. The public alias,
 * pixel size, fill state and accessibility API are stable across app sections. */
export function Icon({name,size=22,filled=false,...p}:{name:string;size?:number;filled?:boolean}&SVGProps<SVGSVGElement>){
  const found=(filled?lookup(filledGlyphs,name):undefined)??lookup(boldGlyphs,name);
  const glyph=found??boldGlyphs.info;
  return <svg data-icon={name} data-icon-pack="phosphor" data-icon-source={glyph.source} data-icon-unknown={found?undefined:true}
    xmlns="http://www.w3.org/2000/svg" width={size} height={size} viewBox="0 0 256 256" fill="currentColor"
    stroke="none" aria-hidden="true" {...p}>{glyph.paths}</svg>;
}

// Only an actual verified flag creates a verification badge. The cut-out check
// is backed by the matching ready-made white seal so it stays legible in any
// color scheme. No change to the server's verification semantics.
export function VerifiedBadge({value,size=17}:{value?:boolean;size?:number}){
  return value===true?<span className="verified-badge" aria-label="Подтверждённый аккаунт" title="Подтверждённый аккаунт Nexus">
    <svg data-icon-pack="phosphor" data-icon-source="seal-check-fill" width={size} height={size} viewBox="0 0 256 256" aria-hidden="true" stroke="none">
      <g fill="#fff">{filledGlyphs.seal.paths}</g>
      <g fill="currentColor">{filledGlyphs.verified.paths}</g>
    </svg>
  </span>:null;
}
