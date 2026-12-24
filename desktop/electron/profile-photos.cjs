'use strict';
const crypto=require('node:crypto');
const MAX=4<<20;
// Photos are public profile assets, not encrypted chat attachments.
function install(C,{id,fault,media,userDTO}) {
 const P=C.prototype,wrap=fn=>function(...args){return this.serial(async()=>{await this.restore();if(!this.user)throw fault('Войдите в Nexus');return fn.call(this,...args);})};
 async function photos(c,uid){
  const list=await c.request('GET','/v1/users/'+id(uid)+'/photos');if(!Array.isArray(list)||list.length>20)throw fault('Некорректная галерея профиля');const ids=list.map(id);if(new Set(ids).size!==ids.length)throw fault('Некорректная галерея профиля');return ids;
 }
 P.listProfilePhotos=wrap(async function(uid){return photos(this,uid)});
 P.getProfilePhoto=wrap(async function(uid,mid){
  id(mid);if(!(await photos(this,uid)).includes(mid))throw fault('Фотография не входит в профиль');
  let r;try{r=await this.fetch(this.base+'/v1/feed/media/'+mid,{method:'GET',redirect:'error',credentials:'omit',headers:{Accept:'image/jpeg,image/png'},signal:AbortSignal.timeout(60000)})}catch{throw fault('Фотография недоступна')}
  if(!r.ok||Number(r.headers.get('content-length'))>MAX)throw fault('Фотография недоступна или превышает лимит');
  const chunks=[];let total=0;for await(const chunk of r.body??[]){total+=chunk.byteLength;if(total>MAX)throw fault('Фотография превышает лимит');chunks.push(Buffer.from(chunk))}
  const bytes=Buffer.concat(chunks,total),mime=this.sniffPublicMedia(bytes);if(!['image/jpeg','image/png'].includes(mime)||r.headers.get('content-type')?.split(';')[0]!==mime)throw fault('Неверный тип фотографии');return{mime,bytes:new Uint8Array(bytes)};
 });
 async function update(c,raw,owner){const u=userDTO(raw);if(u.id!==owner||c.user?.id!==owner)throw fault('Профиль другого пользователя');c.user=u;await c.persistSession();return u;}
 P.addProfilePhoto=wrap(async function(x){
  const owner=this.user.id;if(x?.owner!==owner)throw fault('Профиль изменился');
  if(x.confirmed!==true)throw fault('Подтвердите публичную загрузку');
  const bytes=media.bytes(x.bytes);try{
   if(bytes.length>MAX||!['image/jpeg','image/png'].includes(x.mime)||this.sniffPublicMedia(bytes)!==x.mime)throw fault('Выберите JPEG или PNG до 4 МБ');
   if((await photos(this,owner)).length>=20)throw fault('Максимум 20 фото профиля');
   const boundary='nexus-'+crypto.randomUUID(),head=Buffer.from('--'+boundary+'\r\nContent-Disposition: form-data; name="file"; filename="avatar"\r\nContent-Type: '+x.mime+'\r\n\r\n'),tail=Buffer.from('\r\n--'+boundary+'--\r\n');
   const raw=await this.requestBytes('POST','/v1/users/me/photos',Buffer.concat([head,bytes,tail]),'multipart/form-data; boundary='+boundary,true,1024*1024);
   return update(this,JSON.parse(raw.toString('utf8')),owner);
  }finally{bytes.fill(0)}
 });
 P.changeProfilePhoto=wrap(async function(x){
  const owner=this.user.id;if(x?.owner!==owner||x.confirmed!==true||typeof x.remove!=='boolean')throw fault('Подтвердите изменение своего профиля');
  const mid=id(x.photoId);if(!(await photos(this,owner)).includes(mid))throw fault('Фотография не входит в ваш профиль');
  return update(this,await this.request(x.remove?'DELETE':'PUT','/v1/users/me/photos/'+mid+(x.remove?'':'/primary')),owner);
 });
}
module.exports={install};
