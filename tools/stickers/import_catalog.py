"""Offline Nexus sticker builder. Only the two reviewed inventories can authorize input."""
import argparse, collections, gzip, hashlib, io, json, math, os, re, sys, zipfile
from pathlib import Path, PurePosixPath
from PIL import Image
Image.MAX_IMAGE_PIXELS = 1024**2
PINS = ['56cafd9eefa6f70a60558f9ade85560accf5f2ee8f1aaadc0a08f05e79235402',
        'a9522e632642be0604fefa26a448f37964e2555ce9c833a210c3d28ae236a9f7']
MAX = 512*1024
def check(ok, why='invalid sticker'):
    if not ok: raise ValueError(why)
def sha(b): return hashlib.sha256(b).hexdigest()
def read(a, path, digest):
    e=a.getinfo(path)
    check(0 < e.file_size <= 4*1024**2 and e.file_size <= max(65536, e.compress_size*250), path)
    b=a.read(e)
    check(sha(b)==digest, 'digest '+path)
    return b
def archive(root,p):
    f=root/(p['driveId']+'.zip')
    if not f.exists(): f=root/p.get('archiveName',p.get('archive'))
    check(f.stat().st_size <= 64*1024**2 and sha(f.read_bytes())==p.get('archiveSha256',p.get('archiveSHA256')), str(f))
    z=zipfile.ZipFile(f)
    names=z.namelist()
    check(len(set(names))==len(names)<=2000 and sum(i.file_size for i in z.infolist())<=192*1024**2)
    for n in names: check('..' not in PurePosixPath(n).parts and not n.startswith('/') and '\\' not in n)
    check(any('license' in n.lower() or 'attrib' in n.lower() or 'source-page' in n for n in names))
    return z
def lottie(b):
    # TGS gzip is unpacked once with a hard output ceiling. No URLs, images,
    # fonts, expressions, audio or arbitrary document-provided paths.
    if b.startswith(b'\x1f\x8b'):
        check(len(b)<=256*1024)
        with gzip.GzipFile(fileobj=io.BytesIO(b)) as g: b=g.read(2*1024**2+1)
    check(len(b)<=2*1024**2)
    obj=json.loads(b)
    todo=[(obj,0)]
    count=0
    while todo:
        v,d=todo.pop()
        count+=1
        check(d<=60 and count<=300000)
        if isinstance(v,dict):
            check(not set(v).intersection(('fonts','chars','u','url','href','src','expression','script')))
            check(not isinstance(v.get('x'),str) and not isinstance(v.get('p'),str))
            todo.extend((x,d+1) for x in v.values())
        elif isinstance(v,list): todo.extend((x,d+1) for x in v)
        elif isinstance(v,str): check(len(v)<=1024 and not re.search('://|data:|file:|javascript:',v,re.I))
        elif isinstance(v,(float,int)): check(math.isfinite(v) and abs(v)<=10000000)
    check(0<obj['w']<=1024 and 0<obj['h']<=1024 and 0<obj['fr']<=60)
    steps=obj['op']-obj['ip']
    check(1<steps<=360 and steps/obj['fr']<=6)
    assets=obj.get('assets',[])
    check(len(assets)<=64 and all(set(x)<=set(('id','layers','nm')) for x in assets))
    graph={a['id']:a['layers'] for a in assets}
    def budget(layers,depth=0):
        nonlocal count
        check(depth<10)
        for layer in layers:
            check(layer['ty'] in (0,1,3,4) and 'ef' not in layer)
            count+=1
            # The reviewed Glax curve uses 4,542 recursively expanded vector layers.
            check(count <= (4600 if sha(b)=='24ec10c665449ac8555800e810466d82a56345eac34fc462d6926d3fcbaf18cf' else 512))
            if 'refId' in layer: budget(graph[layer['refId']],depth+1)
    count=0
    budget(obj['layers'])
    return obj

def encode(im,fmt,**opts):
    f=io.BytesIO();im.save(f,format=fmt,**opts);return f.getvalue()

def animate(data, is_vector):
    frames=[]
    if is_vector:
        from rlottie_python import LottieAnimation
        doc=lottie(data)
        steps=doc['op']-doc['ip']
        duration=round(steps*1000/doc['fr'])
        n=min(int(steps),max(2,round(duration*0.024)))
        if sha(data)=='fa3832502a696e0a6a087d2442af51308a0d4ab08dcedce1cf536d8a4cda45cd':
            # This pinned composition exceeds rlottie's path budget. Use
            # the expression-free canvas player offline, never arbitrary JS.
            import base64
            from playwright.sync_api import sync_playwright
            with sync_playwright() as pw:
                browser=pw.chromium.launch(executable_path=os.environ.get('CHROMIUM'))
                page=browser.new_page(offline=True)
                page.set_content('<div id="art" style="width:320px;height:320px"></div>')
                page.add_script_tag(path=os.environ['LOTTIE_PLAYER'])
                page.evaluate("""d=>{window.movie=lottie.loadAnimation({container:document.getElementById('art'),
                    renderer:'canvas',loop:false,autoplay:false,animationData:d})}""",doc)
                for i in range(n):
                    frame=page.evaluate("""f=>{movie.goToAndStop(f,true);return document.querySelector('canvas').toDataURL()}""",int(steps*i/n))
                    frames.append(Image.open(io.BytesIO(base64.b64decode(frame.split(',')[1]))).convert('RGBA'))
                browser.close()
        else:
            with LottieAnimation.from_data(json.dumps(doc)) as anim:
                for i in range(n):
                    frames.append(anim.render_pillow_frame(frame_num=int(steps*i/n),width=320,height=320))
    else:
        with Image.open(io.BytesIO(data),formats=['WEBP']) as im:
            check(im.size==(512,512) and 1<im.n_frames<=180)
            t=0
            for i in range(im.n_frames):
                im.seek(i);im.load()
                delay=im.info['duration']
                check(0<delay<=6000 and t+delay<=6000)
                if i==0 or t>=len(frames)*42:
                    frames.append(im.convert('RGBA').resize((320,320),Image.Resampling.LANCZOS))
                t+=delay
            duration=t
    check(1<len(frames)<=144 and 0<duration<=6000)
    for size,quality,fps in [(320,85,24),(256,78,20),(192,74,16),(160,65,12)]:
        n=min(len(frames),120,max(2,round(duration*fps/1000)))
        sample=[frames[int(i*len(frames)/n)].resize((size,size),Image.Resampling.LANCZOS) for i in range(n)]
        delays=[round((i+1)*duration/n)-round(i*duration/n) for i in range(n)]
        motion=encode(sample[0],'WEBP',save_all=True,append_images=sample[1:],duration=delays,
                      quality=quality,method=3,loop=0,background=(0,0,0,0))
        if len(motion)>MAX:continue
        with Image.open(io.BytesIO(motion)) as im:
            check(1<im.n_frames<=120 and im.mode=='RGBA','animation missing frames or alpha')
            elapsed=0
            for i in range(im.n_frames):
                im.seek(i);im.load();elapsed+=im.info['duration']
            check(0<elapsed<=6000)
        still=max(sample,key=lambda x:x.getchannel('A').resize((16,16)).tobytes().count(255))
        check(still.getbbox())
        return motion,encode(still,'PNG'),size
    raise ValueError('animation does not fit')

NAMES={
 'antimatter-everyday':('Antimatter · Каждый день','Общение','👋'),
 'antimatter-lab-crew':('Antimatter · Лаборатория','Персонажи','🧪'),
 'antimatter-reactions':('Antimatter · Реакции','Эмоции','👍'),
 'huashu-birds':('Птицы Хуашу','Животные','🐦'),
 'r74moji-essentials':('R74 · Пиксели','Эмоции','👾'),
 'gophers-characters':('Гоферы · Герои','Персонажи','🐹'),
 'gophers-goroutines':('Гоферы · Программисты','Персонажи','💻'),
 'gophers-illustrations':('Гоферы · Приключения','Персонажи','🐹'),
 'gophers-illustrations-christmas':('Гоферы · Новый год','Праздники','🎄'),
 'helen-original':('Хелен','Персонажи','💜'),
 'ondo-coffee-company':('Ondo · Кофейня','Еда','☕'),
 'tg-glax-dragon':('Дракон Глакс','Персонажи','🐉'),
 'unwanted-stickers':('Unwanted · Скетчи','Персонажи','✏️'),
 'glax':('Глакс в движении','Анимация','🐉'),
 'noto-faces':('Noto · Настроение','Анимация','😊'),
 'noto-nature':('Noto · Природа','Анимация','🌿'),
 'noto-events':('Noto · Праздники и еда','Анимация','🎉'),
 'xero-01-reactions':('Xero · Реакции','Эмоции','😊'),
 'xero-02-gestures-hearts':('Xero · Жесты и сердца','Эмоции','❤️'),
 'xero-03-animals':('Xero · Зверята','Животные','🐱'),
 'xero-04-celebration-life':('Xero · Праздники','Праздники','🎉'),
 'ru-daily':('На каждый день','На русском','👋'),
 'ru-friends':('Любимым и друзьям','На русском','❤️'),
 'ru-reactions':('Эмоции и реакции','На русском','😄')}
WORDS={'улыбка радость весело счастье':'smil grin laugh happy joy lol', 'привет пока':'hi hello wave bye',
       'спасибо отлично да класс':'thumb yes approve ok good thanks','сон спокойной ночи':'sleep tired bed',
       'любовь сердце поцелуй':'heart love kiss romantic','злость гнев':'angry mad rage',
       'грусть плач слёзы':'cry sad tear','удивление шок':'surpris shock wow','кот кошка':'cat kitten',
       'собака щенок':'dog puppy','огонь':'fire flame','праздник ура':'party confetti celebrate',
       'смешно смех':'rofl laugh tears joy','нет':'no negative disagree','кофе':'coffee','птица':'bird'}
def group(p,s):
    if 'packId' in p:return re.sub('(-curated|-part)?-0[123]$','',p['packId'])
    k=p['formatGroup']
    if k=='russian':return p['manifest']['id']
    if k=='xero':return re.sub('-[12]$','',p['manifest']['pack'].lower())
    if k=='noto':return {'Smileys and emotions':'noto-faces','Animals and nature':'noto-nature'}.get(s['category'],'noto-events')
    return k
def build(root,out,version):
    packs={};seen=set();assets=out/'assets';assets.mkdir(exist_ok=True,parents=True)
    notices={};audit=[]
    def blob(b):
        check(0<len(b)<=MAX)
        h=sha(b);dest=assets/h
        if not dest.exists() or sha(dest.read_bytes())!=h:dest.write_bytes(b)
        return h
    for i,name in enumerate(['catalog.json','catalog-supplement.json']):
        path=root/name
        if not path.exists():path=root/('cat%d.json'%i)
        check(path.stat().st_size<=2**20 and sha(path.read_bytes())==PINS[i],'unreviewed inventory')
        for p in json.loads(path.read_bytes())['packs']:
            m=p.get('manifest',p);kind=p.get('formatGroup','static')
            with archive(root,p) as z:
                for s in m['stickers']:
                    key=group(p,s)
                    title,cat,emoji=NAMES[key]
                    if key not in packs:
                        license=m['license']
                        check(license in ('CC-BY-4.0','CC-BY-SA-4.0','CC0-1.0 AND CC-BY-4.0','CC-BY-4.0 AND MIT','CC-BY-2.0','MIT (Microsoft artwork)'))
                        link=m.get('licenseUrl') or ('https://opensource.org/license/mit' if 'MIT' in license else 'https://creativecommons.org/licenses/'+('by-sa' if 'SA' in license else 'by')+'/4.0/')
                        author=m.get('author','Microsoft Corporation')
                        source=m.get('source') or ('https://github.com/maximusmaximus/xeroemoji' if kind=='xero' else 'https://googlefonts.github.io/noto-emoji-files/?view=docs')
                        credit=m.get('attribution') or (author+' · '+license)
                        changes='Кириллица и вёрстка Nexus' if kind=='russian' else ('Адаптация в WebP и PNG' if kind in ('noto','glax') else 'Подготовлено в PNG')
                        if 'MIT' in license:
                            mit=next(x for x in z.namelist() if x.endswith(('MICROSOFT-LICENSE.txt','fluent-emoji-MIT-LICENSE.txt')))
                            credit+='\n'+z.read(mit).decode('utf-8-sig')
                        packs[key]=dict(id='builtin-public-'+key,title=title,category=cat,author=author,license=license,
                            licenseUrl=link,source=source,attribution=credit,description=title+' · '+changes,version=version,cover='',stickers=[])
                    pack=packs[key]
                    src=s.get('webp',s);path=src.get('archivePath') or src.get('file') or src.get('path')
                    data=read(z,path,src['sha256'])
                    check(len(data)==src['bytes'] and sha(data) not in seen,'duplicate or size '+path);seen.add(sha(data))
                    if kind in ('noto','glax'):
                        if kind=='noto':read(z,s['lottie']['path'],s['lottie']['sha256'])
                        data,still,size=animate(data,kind=="glax")
                        fmt='webp'
                    else:
                        with Image.open(io.BytesIO(data),formats=['PNG']) as im:
                            check(im.size==(512,512) and im.n_frames==1 and ('A' in im.getbands() or 'transparency' in im.info),path)
                            im.load()
                        still=data;size=512;fmt='png'
                    code=s.get('codepoint','')
                    sym=s.get('emojis') or ([s['emoji']] if s.get('emoji') else [])
                    if not sym and code:sym=[''.join(chr(int(v,16)) for v in re.split('[-_ ]',code))]
                    tags=[s.get('label',''),s.get('name',''),s.get('id','')]+s.get('tags',[])
                    term=' '.join(tags).lower().replace('-',' ').replace('_',' ').replace(':',' ')
                    tags.extend(k for k,words in WORDS.items() if any(re.search(r'\b'+w,term) for w in words.split()))
                    uid='nx-'+src['sha256'][:32]
                    item=dict(id=uid,packId=pack['id'],format=fmt,width=size,height=size,sha256=blob(data),preview=blob(still),
                              emoji=sym or [emoji],keywords=list(dict.fromkeys([title,cat]+[t[:100] for t in tags if t])))
                    pack['stickers'].append(item)
                    if not pack['cover']:pack['cover']=uid
                    audit.append(dict(id=uid,archive=p.get('archiveSha256',p.get('archiveSHA256')),file=path,sourceDigest=src['sha256'],source=s.get('sourceUrl',src.get('source',pack['source'])),changes=s.get('changes',s.get('modification',pack['description']))))
    check(len(audit)==920 and len(packs)==24)
    for p in packs.values():
        p['count']=len(p['stickers'])
        check(p['count']<=100)
    doc={'version':version,'packs':sorted(packs.values(),key=lambda x:x['category']!='На русском')}
    for name,obj in [('catalog.json',doc),('provenance.json',audit)]:
        (out/name).write_text(json.dumps(obj,ensure_ascii=False,separators=(',',':')))
    (out/'CREDITS.txt').write_text('\n\n'.join('\n'.join(str(p[k]) for k in ('title','author','license','licenseUrl','source','description','attribution')) for p in packs.values()))
    print('OK',len(packs),len(seen))
if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('input',type=Path);parser.add_argument('output',type=Path)
    parser.add_argument('--version',type=int,default=1)
    a=parser.parse_args()
    check(0<a.version<=1000000)
    build(a.input,a.output,a.version)
