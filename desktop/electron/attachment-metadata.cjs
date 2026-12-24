'use strict';
// Renderer-supplied values are untrusted; keep this small payload validated
// before it enters the authenticated, encrypted NXMF descriptor.
function attachmentMetadata(p){
  const meta={};
  for(const key of ['duration','width','height'])if(p[key]!==undefined){
    if(typeof p[key]!=='number'||!Number.isFinite(p[key])||p[key]<=0)throw Error('Некорректные метаданные.');
    meta[key]=p[key];
  }
  if(p.waveform!==undefined){
    if(p.kind!=='voice'||!Array.isArray(p.waveform)||p.waveform.length<1||p.waveform.length>512||![...p.waveform].every(n=>Number.isInteger(n)&&n>=0&&n<=256))throw Error('Некорректная форма голосового сообщения.');
    meta.waveform=[...p.waveform];
  }
  return meta;
}
module.exports={attachmentMetadata};
