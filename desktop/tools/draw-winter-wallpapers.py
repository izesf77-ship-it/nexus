#!/usr/bin/env python3
"""Original Nexus winter wallpaper artwork, built from vector primitives.
No external image or library dependencies. Deterministic output, no raster images.
"""
from pathlib import Path
import math
import random

OUT = Path(__file__).resolve().parents[1] / "src" / "assets"
OUT.mkdir(exist_ok=True)
W, H = 1440, 1000

def star(x, y, r, color, opacity):
    # A delicate four-point snow sparkle.
    d = f"M{x:.2f} {y-r:.2f} Q{x+r*.13:.2f} {y-r*.13:.2f} {x+r:.2f} {y:.2f} Q{x+r*.13:.2f} {y+r*.13:.2f} {x:.2f} {y+r:.2f} Q{x-r*.13:.2f} {y+r*.13:.2f} {x-r:.2f} {y:.2f} Q{x-r*.13:.2f} {y-r*.13:.2f} {x:.2f} {y-r:.2f}Z"
    return f'<path d="{d}" fill="{color}" opacity="{opacity:.2f}"/>'

def tree(x, y, h, opacity, color):
    # Individually varied fir trees: eight tiers with natural irregularity.
    r = random.Random(round(x * 13 + y * 17 + h * 29))
    top = y-h
    p = [(x,top)]
    for i in range(1,9):
        a = i/8
        w = h * (.032 + .16*a) * r.uniform(.86,1.10)
        py = top + h*a
        p.extend([(x-w,py),(x-w*.54,py-h*.038)])
    p.extend([(x-h*.023,y),(x-h*.019,y+h*.045),(x+h*.019,y+h*.045),(x+h*.023,y)])
    for i in range(8,0,-1):
        a=i/8
        w=h*(.032+.16*a)*r.uniform(.87,1.10)
        py=top+h*a
        p.extend([(x+w*.54,py-h*.038),(x+w,py)])
    pts=' '.join(f'{a:.1f},{b:.1f}' for a,b in p)
    return f'<polygon points="{pts}" fill="{color}" opacity="{opacity:.2f}"/>'

def house(x, y, size, mode):
    col = '#16344a' if mode=='night' else '#7899ac'
    roof = '#264658' if mode=='night' else '#9ab8ca'
    snow = '#6f9fae' if mode=='night' else '#f7fbff'
    glow = '#e3b878' if mode=='night' else '#b77c40'
    return f'''<g transform="translate({x} {y}) scale({size})" opacity=".65">
      <path d="M-25 -5 V25 H25 V-5L0 -22Z" fill="{col}"/>
      <path d="M-33 -5 L0 -31 L33 -5 L25 0 L0 -20 L-25 0Z" fill="{roof}"/>
      <path d="M-32 -6 L0 -32 L32 -6 L27 -7 L0 -23 L-27 -7Z" fill="{snow}" opacity=".72"/>
      <rect x="11" y="-25" width="7" height="13" rx="1" fill="{roof}"/>
      <rect x="-16" y="6" width="10" height="11" rx="1" fill="{glow}"/>
      <rect x="6" y="6" width="10" height="11" rx="1" fill="{glow}"/>
      <path d="M-11 6 V17 M-16 11.5 H-6 M11 6 V17 M6 11.5 H16" stroke="{col}" stroke-width="1.5"/>
      <path d="M-30 27 H30" stroke="{snow}" stroke-width="5" stroke-linecap="round"/>
    </g>'''

def wallpaper(mode):
    night = mode=='night'
    rng = random.Random(261224)
    colors = ("#0d2135","#102b40","#102633","#233f58","#20525b","#6b9fbb","#e0bc7e") if night else ("#eaf5fa","#d5e8f1","#d7efed","#c7dce8","#b0d1d0","#6d99b0","#bd954f")
    sky1,sky2,sky3,mountain,aurora,snow,gold=colors
    fir_back='#32606d' if night else '#99bcc4'
    fir_front='#183f51' if night else '#7da4b2'
    ground_back='#153749' if night else '#c3dce6'
    ground_front='#17364a' if night else '#adcbd8'
    sky_glow='#517d9e' if night else '#ffffff'
    twinkle='#c7eaf0' if night else '#719aaf'
    p=[f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" preserveAspectRatio="xMidYMid slice">','<title>Nexus — winter '+mode+'</title>','<desc>Original stylised winter forest and distant snowy village with soft aurora. Nexus Desktop.</desc>',
    f'''<defs>
      <linearGradient id="sky" x2=".66" y2="1" gradientUnits="objectBoundingBox"><stop stop-color="{sky1}"/><stop offset=".54" stop-color="{sky2}"/><stop offset="1" stop-color="{sky3}"/></linearGradient>
      <radialGradient id="glow"><stop stop-color="{sky_glow}" stop-opacity=".36"/><stop offset="1" stop-color="{sky_glow}" stop-opacity="0"/></radialGradient>
      <linearGradient id="aurora" x2="0" y2="1"><stop stop-color="{aurora}" stop-opacity=".15"/><stop offset=".5" stop-color="{aurora}" stop-opacity=".39"/><stop offset="1" stop-color="{aurora}" stop-opacity="0"/></linearGradient>
      <linearGradient id="mtn" x2="0" y2="1"><stop stop-color="{mountain}" stop-opacity=".54"/><stop offset="1" stop-color="{mountain}" stop-opacity="0"/></linearGradient>
      <radialGradient id="warm"><stop stop-color="{gold}" stop-opacity=".24"/><stop offset="1" stop-color="{gold}" stop-opacity="0"/></radialGradient>
      <radialGradient id="moon"><stop stop-color="{twinkle}" stop-opacity=".16"/><stop offset=".55" stop-color="{twinkle}" stop-opacity=".09"/><stop offset="1" stop-color="{twinkle}" stop-opacity="0"/></radialGradient>
    </defs>''',
    '<rect width="1440" height="1000" fill="url(#sky)"/>',
    '<ellipse cx="1130" cy="214" rx="560" ry="420" fill="url(#glow)"/>',
    '<ellipse cx="1138" cy="236" rx="115" ry="115" fill="url(#moon)"/>',
    f'<circle cx="1138" cy="236" r="44" stroke="{twinkle}" stroke-opacity=".22" fill="{twinkle}" fill-opacity=".08" stroke-width="1"/>',
    '<g fill="url(#aurora)"><path d="M-70 245 C220 94 451 318 712 158 S1220 -28 1510 91 L1510 254 C1220 120 1020 358 716 287 S240 222 -70 393Z"/><path opacity=".60" d="M-90 432 C230 281 351 414 612 282 C891 140 1185 452 1500 223V439 C1222 479 930 293 620 392 S190 487 -90 558Z"/></g>',
    '<path d="M0 667 L100 575 179 632 276 520 366 620 479 435 588 592 661 549 721 632 852 524 921 562 1030 432 1161 600 1213 552 1325 624 1440 536 V815 H0Z" fill="url(#mtn)"/>',
    f'<path d="M276 520 366 620 479 435 588 592 661 549 721 632 M852 524 921 562 1030 432 1161 600" fill="none" stroke="{twinkle}" stroke-opacity=".09" stroke-width="2"/>',
    f'<path d="M0 795Q205 689 480 783T938 780T1440 740V1000H0Z" fill="{ground_back}" opacity=".68"/>',
    f'<path d="M0 882Q280 806 519 892T1000 877T1440 846V1000H0Z" fill="{ground_front}" opacity=".65"/>',
    ]
    # A distant winter forest silhouettes, kept below the most important message area.
    for x in range(-25,W+30,30):
        y=808+math.sin(x/135)*25+rng.uniform(-15,15)
        h=rng.uniform(35,108)
        p.append(tree(x+rng.uniform(-10,10),y,h,.36 if night else .43,fir_back))
    # Tiny village on right, warm windows very soft and unobtrusive.
    for x,y,size in [(1092,831,.85),(1158,839,1.1),(1228,827,.82)]:
        p.append(f'<ellipse cx="{x}" cy="{y+9}" rx="76" ry="59" fill="url(#warm)"/>')
        p.append(house(x,y,size,mode))
    # Foreground pines framing the edges and occupying bottom third only.
    groups=[(-35,1010,370), (47,980,274), (115,993,215),(192,978,132),(248,1013,154),(355,1012,78),
            (1098,1003,108),(1170,1017,185),(1274,997,220),(1363,1014,320),(1443,1014,404)]
    for x,y,h in groups:
        p.append(tree(x,y,h,.86 if night else .68,fir_front))
    # Warm holiday lights on the two framing spruce trees, never across message text.
    for cx,base,ht in [(47,980,274),(1363,1014,320)]:
        tip=base-ht-5
        p.append(f'<circle cx="{cx}" cy="{tip}" r="22" fill="url(#warm)"/>')
        # A tiny classic five-point ornament at the top of each spruce.
        pts=[]
        for i in range(10):
            a=-math.pi/2+i*math.pi/5
            r=10 if i%2==0 else 4.2
            pts.append(f'{cx+math.cos(a)*r:.1f},{tip+math.sin(a)*r:.1f}')
        p.append(f'<polygon points="{" ".join(pts)}" fill="{gold}" opacity="{.72 if night else .62}"/>')
        for lift,count in [(.22,3),(.4,4),(.58,5),(.74,6)]:
            w=ht*(.025+.15*lift)*.74
            cy=base-ht+ht*lift
            for n in range(count):
                x=cx-w+2*w*n/(count-1)
                y=cy+ht*.037*math.sin(math.pi*n/(count-1))
                p.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="8" fill="url(#warm)"/>')
                p.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="1.85" fill="{gold}" opacity="{.73 if night else .62}"/>')
    # Fine hanging ornaments in the top-right sky. Keep them subtle so
    # their outlines stay behind live message bubbles rather than compete.
    for x,y,r in [(1192,75,10),(1268,126,14),(1378,65,8)]:
        p.append(f'<path d="M{x} 0V{y-r-4}" stroke="{gold}" stroke-opacity=".20" stroke-width="1"/>')
        p.append(f'<circle cx="{x}" cy="{y}" r="{r*3}" fill="url(#warm)" opacity=".7"/>')
        p.append(f'<rect x="{x-3}" y="{y-r-5}" width="6" height="5" rx="1" fill="{gold}" opacity=".36"/>')
        p.append(f'<circle cx="{x}" cy="{y}" r="{r}" fill="{gold}" fill-opacity=".08" stroke="{gold}" stroke-opacity=".38" stroke-width="1.3"/>')
        p.append(star(x,y,r*.58,gold,.42))
    # Fine snow on branches and stars, intentionally low contrast to avoid visual noise.
    for i in range(180):
        x=rng.uniform(0,W); y=rng.uniform(0,H)
        rad=rng.choices([.7,1.05,1.45,2,2.7],weights=[28,32,25,11,4])[0]
        op=rng.uniform(.09,.28 if night else .25)
        p.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{rad}" fill="{snow}" opacity="{op:.2f}"/>')
    for x,y,r in [(97,126,6),(237,312,4),(355,100,5),(610,205,5),(803,87,7),(1001,355,4),(1286,140,6),(1370,400,4),(458,384,4)]:
        p.append(star(x,y,r,twinkle,.22 if night else .27))
    p.append(star(1140,178,10,gold,.35 if night else .34))
    p.append('</svg>\n')
    return '\n'.join(p)

for mode in ('night','day'):
    (OUT/f'winter-{mode}.svg').write_text(wallpaper(mode),encoding='utf-8')
