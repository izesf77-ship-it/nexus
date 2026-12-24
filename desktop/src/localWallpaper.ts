const MAX_INPUT=12*1024*1024,MAX_DATA=400*1024,MAX_SIDE=1920;
export const validWallpaperPhoto=(photo:unknown):photo is string=>typeof photo==='string'&&photo.length<=MAX_DATA&&/^data:image\/jpeg;base64,\/[9]j\/[A-Za-z0-9+/]*={0,2}$/.test(photo);
export async function makeLocalWallpaper(file:File):Promise<string>{
 if(!['image/jpeg','image/png','image/webp'].includes(file.type)||file.size<=0||file.size>MAX_INPUT)throw Error('Выберите JPEG, PNG или WebP до 12 МБ.');
 const bitmap=await createImageBitmap(file);
 try{
  if(!bitmap.width||!bitmap.height||bitmap.width*bitmap.height>40_000_000)throw Error('Изображение слишком большое.');
  const canvas=document.createElement('canvas'),ratio=Math.min(1,MAX_SIDE/Math.max(bitmap.width,bitmap.height));canvas.width=Math.max(1,Math.round(bitmap.width*ratio));canvas.height=Math.max(1,Math.round(bitmap.height*ratio));
  const ctx=canvas.getContext('2d');if(!ctx)throw Error('Не удалось обработать фото.');
  ctx.fillStyle='#252932';ctx.fillRect(0,0,canvas.width,canvas.height);ctx.drawImage(bitmap,0,0,canvas.width,canvas.height);
  for(const quality of [.84,.7,.5,.3]){const data=canvas.toDataURL('image/jpeg',quality);if(validWallpaperPhoto(data))return data}
  throw Error('Фото не помещается в локальный лимит. Выберите более простое изображение.');
 }finally{bitmap.close()}
}
