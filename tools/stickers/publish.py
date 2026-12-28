"""Transactional, operator-only catalog publication. No public HTTP upload route."""
import argparse, io, json, os, re, hashlib
from pathlib import Path
from PIL import Image

def require(test,reason):
    if not test: raise ValueError(reason)

def inspect(root,item,key,fmt):
    digest=item[key]
    require(re.fullmatch('[a-f0-9]{64}',digest),'digest')
    path=root/'assets'/digest
    require(not path.is_symlink() and 0<path.stat().st_size<=524288,'asset bounds')
    b=path.read_bytes()
    require(hashlib.sha256(b).hexdigest()==digest,'content mismatch')
    with Image.open(io.BytesIO(b),formats=[fmt.upper()]) as image:
        require(image.size==(item['width'],item['height']) and max(image.size)<=512,'size')
        require(image.mode in ['RGBA','LA'] or 'transparency' in image.info,'missing alpha')
        require((fmt=='png' and image.n_frames==1) or (fmt=='webp' and 1<image.n_frames<=120),'frame count')
        total=0
        for i in range(image.n_frames):
            image.seek(i);image.load()
            if fmt=='webp':
                delta=image.info['duration']
                require(10<=delta<=6000,'delay')
                total+=delta
        require(total<=6000,'duration')
    return b

def publish(root,reviewed,write):
    path=root/'catalog.json'
    require(path.stat().st_size<=3200000,'catalog size')
    raw=path.read_bytes()
    require(hashlib.sha256(raw).hexdigest()==reviewed,'manifest not approved')
    doc=json.loads(raw)
    require(0<doc['version']<=1000000 and 1<=len(doc['packs'])<=256,'version')
    ids=set();assets={};animated=0;ru=0;count=0
    for p in doc['packs']:
        require(re.fullmatch('builtin-public-[a-z0-9-]{1,49}',p['id']) and p['id'] not in ids,'pack id')
        ids.add(p['id'])
        require(p['license'] and p['author'] and p['attribution'] and p['source'],'rights')
        require(p['count']==len(p['stickers']) and 1<=p['count']<=100,'count')
        require(p['cover'] in {s['id'] for s in p['stickers']},'cover')
        for s in p['stickers']:
            require(s['packId']==p['id'] and s['id'] not in ids and re.fullmatch('nx-[a-f0-9]{32}',s['id']),'sticker id')
            ids.add(s['id']);count+=1
            require(s['format'] in ('png','webp') and bool(s['emoji']) and bool(s['keywords']),'format')
            require((s['preview']==s['sha256'])==(s['format']=='png'),'preview')
            if p['category']=='На русском':ru+=1
            if s['format']=='webp':animated+=1
            for key,fmt in [('sha256',s['format']),('preview','png')]:
                if s[key] not in assets:assets[s[key]]=inspect(root,s,key,fmt)
    print(f"verified {len(doc['packs'])} packs, {count} stickers, {animated} animations, {ru} Russian labels, {len(assets)} unique blobs")
    if not write:return
    import psycopg
    with psycopg.connect(os.environ['NEXUS_DATABASE_URL']) as db:
        db.execute('SELECT pg_advisory_xact_lock(576120061)')
        db.execute('CREATE TEMP TABLE stage_stickers(digest text, content bytea) ON COMMIT DROP')
        with db.cursor().copy('COPY stage_stickers (digest,content) FROM STDIN') as cp:
            for key,b in assets.items():cp.write_row((key,b))
        added=db.execute('INSERT INTO nexus_sticker_assets SELECT * FROM stage_stickers ON CONFLICT DO NOTHING').rowcount
        existing=db.execute('SELECT version,manifest FROM nexus_sticker_catalog ORDER BY version DESC LIMIT 1').fetchone()
        if existing and existing[0]==doc['version']:
            require(existing[1]==doc,'same revision has different content')
        else:
            require(not existing or existing[0]<doc['version'],'refusing rollback')
            db.execute('INSERT INTO nexus_sticker_catalog(version,manifest) VALUES (%s,%s::jsonb)',(doc['version'],raw.decode()))
        print('new assets',added)
if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('folder',type=Path)
    parser.add_argument('--approved-sha256',required=True)
    parser.add_argument('--apply',action='store_true')
    a=parser.parse_args()
    publish(a.folder,a.approved_sha256,a.apply)
