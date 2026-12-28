#!/usr/bin/env python3
"""Build a static, offline-capable copy of Nexus. Never connects to the VPS."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import zipfile

SITE = Path(__file__).resolve().parents[1] / 'site'
MANIFEST = SITE / 'download/version.json'
FORMATS = {'android': 'apk', 'windows': 'exe', 'ios': 'ipa'}

def check_release(key, meta, directory):
    name = meta['file']
    if not re.fullmatch(r'nexus-[\w.-]+\.' + FORMATS[key], name, re.I | re.ASCII):
        raise ValueError(f'Unexpected file name for {key}')
    src = directory / name
    sha = hashlib.sha256()
    with src.open('rb') as binary:
        for chunk in iter(lambda: binary.read(1 << 20), b''):
            sha.update(chunk)
    if src.stat().st_size != meta['size_bytes'] or sha.hexdigest() != meta['sha256']:
        raise ValueError(f'Size or SHA-256 mismatch for {name}')
    return src

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='A new directory outside the site source')
    parser.add_argument('--files', type=Path, default=SITE / 'download', help='Release files from CI')
    parser.add_argument('--platforms', choices=FORMATS, nargs='+', default=['android'])
    parser.add_argument('--zip', action='store_true', help='Also create a ZIP next to the directory')
    args = parser.parse_args()
    out = args.out.resolve()
    if SITE in out.parents or out.exists():
        parser.error('Choose a new directory outside site/')
    versions = json.loads(MANIFEST.read_text(encoding='utf8'))
    selected = {k: v for k, v in versions.items() if k not in ('ios','windows')} if 'android' in args.platforms else {}
    files = []
    for key in dict.fromkeys(args.platforms):
        if key != 'android':
            selected[key] = versions[key]
        files.append(check_release(key, versions if key=='android' else versions[key], args.files))
    out.mkdir(parents=True)
    for folder in ('assets','.well-known'):
        shutil.copytree(SITE / folder, out / folder)
    for file in [*SITE.glob('*.html'), SITE/'sitemap.xml', SITE/'robots.txt']:
        shutil.copyfile(file, out / file.name)
    (out / 'download').mkdir()
    for file in files:
        shutil.copyfile(file, out / 'download' / file.name)
    data = json.dumps(selected, ensure_ascii=False, indent=2)
    (out/'download/version.json').write_text(data + '\n', encoding='utf8')
    # Local file previews do not support fetch or external SVG symbol references.
    index = (out/'index.html').read_text(encoding='utf8')
    symbols = (out/'assets/img/ui.svg').read_text(encoding='utf8').replace('<svg ', '<svg style="display:none" ', 1)
    index = index.replace('assets/img/ui.svg#', '#').replace('<body>', '<body>\n' + symbols)
    offline = '<script>if(location.protocol==="file:")window.offlineReleases=' + data.replace('<',r'\u003c') + ';</script>'
    (out/'index.html').write_text(index.replace('</head>',offline+'\n</head>'),encoding='utf8')
    for item in [out, *out.rglob('*')]:
        item.chmod(0o755 if item.is_dir() else 0o644)
    if args.zip:
        with zipfile.ZipFile(str(out)+'.zip','x',zipfile.ZIP_DEFLATED) as archive:
            for file in sorted(out.rglob('*')):
                if file.is_file():
                    archive.write(file, file.relative_to(out),
                                  zipfile.ZIP_STORED if file.suffix in {'.apk','.ipa','.exe'} else zipfile.ZIP_DEFLATED)
    print(f'Prepared {out} with {len(files)} verified release(s)')

if __name__ == '__main__':
    main()
