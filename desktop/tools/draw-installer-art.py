#!/usr/bin/env python3
"""Regenerate the original Nexus Windows installer branding bitmaps.

Build-time design tool only; the EXE embeds finished BMPs and does not need
Python, Pillow, a font, an internet connection or third-party artwork.
"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont, ImageFilter
import argparse
import math
import random
import struct

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build"
S = 4
FONT_DIR = Path("/usr/share/fonts/truetype/dejavu")
ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument("--font-dir", type=Path, default=FONT_DIR,
                help="directory containing DejaVuSans.ttf and DejaVuSans-Bold.ttf")
ap.add_argument("--preview", type=Path, help="optionally save a labelled wizard mockup PNG")
args = ap.parse_args()
LOGO = Image.open(ROOT / "public" / "nexus-icon.png").convert("RGB")
BASE = (7, 23, 36)
GOLD = (218, 175, 104)
MINT = (104, 221, 207)
WHITE = (235, 248, 249)
SOFT = (157, 192, 201)

def F(size, bold=False):
    return ImageFont.truetype(str(args.font_dir / ("DejaVuSans-Bold.ttf" if bold else "DejaVuSans.ttf")), round(size * S))

def dims(x):
    return int(round(x * S))

def xy(pt):
    return tuple(dims(v) for v in pt)

def clamp(value):
    return min(255, max(0, round(value)))

def text_track(d, center, top, value, size, spacing, fill, bold=False):
    font = F(size, bold)
    advances = [d.textlength(c, font=font) for c in value]
    width = sum(advances) + dims(spacing) * max(0, len(value)-1)
    x = dims(center) - width / 2
    for char, w in zip(value, advances):
        d.text((round(x),dims(top)), char, font=font, anchor="lt", fill=fill)
        x += w+dims(spacing)

def line(d, points, fill, width=1):
    d.line([xy(p) for p in points], fill=fill, width=max(1,dims(width)), joint="curve")

def poly(d, points, fill):
    d.polygon([xy(p) for p in points], fill=fill)

def circle(d, x, y, radius, fill, outline=None, width=1):
    d.ellipse(xy((x-radius,y-radius,x+radius,y+radius)), fill=fill, outline=outline, width=max(1,dims(width)))

def arcpts(cx,cy,rx,ry,angle1,angle2,n=36):
    return [(cx+rx*math.cos(math.radians(a)),cy+ry*math.sin(math.radians(a)))
            for a in [angle1+(angle2-angle1)*k/(n-1) for k in range(n)]]

def glow(bg,x,y,r,color,alpha):
    ov=Image.new("RGBA",bg.size)
    d=ImageDraw.Draw(ov)
    circle(d,x,y,r,color+(alpha,))
    bg.alpha_composite(ov.filter(ImageFilter.GaussianBlur(dims(r*.52))))

def brand_mark(bg,cx,cy,size):
    # Use the exact Nexus logo already present in the repository, not a tracing.
    icon=LOGO.resize((dims(size),dims(size)),Image.Resampling.LANCZOS)
    mask=Image.new("L",icon.size)
    ImageDraw.Draw(mask).rounded_rectangle((0,0,icon.width-1,icon.height-1),radius=dims(size*.22),fill=255)
    left,top=dims(cx-size/2),dims(cy-size/2)
    d=ImageDraw.Draw(bg)
    d.rounded_rectangle((left-dims(1),top-dims(1),left+icon.width+dims(1),top+icon.height+dims(1)),
                        radius=dims(size*.22+1),fill=(107,179,187,86))
    bg.paste(icon,(left,top),mask)

def fir(d,x,bottom,height,color,snow=False):
    for k in range(5):
        y=bottom-height+height*.145*k
        w=height*(.085+.031*k)
        poly(d,[(x,y),(x-w,y+height*.42),(x+w,y+height*.42)],color)
        if snow:
            line(d,[(x-w*.83,y+height*.395),(x,y+height*.36)],(122,171,183,95),.65)

def star(d,x,y,r,color):
    points=[]
    for i in range(8):
        a=-math.pi/2+i*math.pi/4
        rr=r if i%2==0 else r*.26
        points.append((x+math.cos(a)*rr,y+math.sin(a)*rr))
    poly(d,points,color)

def sidebar(uninstall=False):
    w,h=164,314
    canvas=Image.new("RGBA",(w*S,h*S))
    p=canvas.load()
    # Polar illumination at the logo plus a turquoise fade near the horizon.
    for y in range(h*S):
        Y=y/(h*S)
        for x in range(w*S):
            X=x/(w*S)
            g=math.exp(-((X-.50)**2/(.38**2)+(Y-.24)**2/(.29**2)))
            aurora=math.exp(-((X-1.10)**2/(.82**2)+(Y-.69)**2/(.29**2)))
            p[x,y]=tuple(clamp(a+b*g+c*aurora) for a,b,c in zip(BASE,(7,24,33),(3,28,30)))+(255,)
    d=ImageDraw.Draw(canvas,"RGBA")
    # Refined thin orbit motif and sparse snow: decor, never competing with logo.
    for radius, color in [(55,(78,172,174,45)),(62,(82,157,166,28))]:
        line(d,arcpts(82,88,radius,radius*.79,192,346),color,0.68)
        line(d,arcpts(82,88,radius,radius*.79,17,141),color,0.6)
    rand=random.Random(24122026)
    for i in range(78):
        x=rand.uniform(4,w-4); y=rand.uniform(7,h-8)
        if 19<x<145 and 34<y<184: continue
        r=rand.choice((.32,.42,.55,.72))
        circle(d,x,y,r,(147,211,213,rand.randint(33,91)))
    # Distant mountains and foreground layered evergreens.
    poly(d,[(-12,236),(16,202),(35,223),(67,185),(95,226),(119,198),(141,228),(178,189),(178,314),(-12,314)],(20,54,67,255))
    poly(d,[(-12,256),(13,236),(38,249),(78,222),(115,245),(142,228),(169,245),(169,314),(-12,314)],(15,46,57,255))
    for x,b,ht in [(8,287,54),(18,294,43),(30,299,36),(48,299,49),(67,288,29),(96,293,33),(120,287,43),(135,293,61),(153,296,49)]:
        fir(d,x,b,ht,(18,52,62,255),True)
    poly(d,[(-8,288),(21,282),(51,291),(77,287),(103,282),(135,291),(170,281),(170,314),(-8,314)],(10,31,43,255))
    fir(d,24,278,67,(22,69,76,255),True)
    fir(d,139,282,58,(22,63,74,255),True)
    # Gold lights are small accents on the two trees, not a full-width decoration.
    lights=[(24,216),(19,238),(31,244),(17,255),(28,260),(14,269),(32,272),
            (139,229),(134,247),(145,252),(131,261),(147,272)]
    if not uninstall:
        for x,y in lights: glow(canvas,x,y,2.1,GOLD,48)
    d=ImageDraw.Draw(canvas,"RGBA")
    if not uninstall:
        for x,y in lights[1:]: circle(d,x,y,.8,(241,202,135,222))
        star(d,24,216,3.8,(239,196,120,255));star(d,139,229,3.2,(239,196,120,224))
    # Central brand lockup, high contrast and generous clear space.
    brand_mark(canvas,82,83,70)
    d=ImageDraw.Draw(canvas,"RGBA")
    text_track(d,82,130,"NEXUS",25,1.3,WHITE,True)
    text_track(d,82,162,"D E S K T O P",10,-.1,(168,215,217),True)
    line(d,[(60,184),(104,184)],(219,180,112,175),.8)
    star(d,82,184,2.5,GOLD+(255,))
    text_track(d,82,194,"КЛИЕНТ ДЛЯ ПК" if uninstall else "ЗИМНЯЯ СЕРИЯ",8.0,.62,(178,206,211),True)
    # Dark footer and a small editorial accent below the scene.
    d.rectangle(xy((0,298,w,314)),fill=(7,22,32,255))
    line(d,[(16,298),(148,298)],(75,133,141,108),.6)
    text_track(d,82,303,"ZOOMIX",7.5,1.1,(137,176,185),True)
    return canvas.convert("RGB").resize((w,h),Image.Resampling.LANCZOS)

def header():
    # MUI2's header area is usually white. A rounded dark badge sits within
    # a white canvas so it blends with the system page title instead of forming
    # a harsh rectangular boundary.
    w,h=150,57
    bg=Image.new("RGBA",(w*S,h*S),(255,255,255,255))
    card=Image.new("RGBA",bg.size)
    px=card.load()
    for y in range(h*S):
        for x in range(w*S):
            X=x/(w*S); Y=y/(h*S)
            g=math.exp(-((X-.67)**2/(.54**2)+(Y-.32)**2/(.65**2)))
            px[x,y]=(clamp(7+8*g),clamp(23+32*g),clamp(36+28*g),255)
    mask=Image.new("L",bg.size)
    ImageDraw.Draw(mask).rounded_rectangle(xy((3,4,146,53)),radius=dims(9),fill=255)
    bg.paste(card,(0,0),mask)
    d=ImageDraw.Draw(bg,"RGBA")
    line(d,arcpts(136,35,38,20,131,259),(88,166,171,94),.7)
    line(d,arcpts(135,36,43,24,137,264),(88,166,171,54),.65)
    brand_mark(bg,27,28.5,34)
    d=ImageDraw.Draw(bg,"RGBA")
    d.text(xy((50,15.2)),"NEXUS",font=F(19,True),anchor="lt",fill=WHITE)
    d.text(xy((51,37)),"DESKTOP",font=F(8,True),anchor="lt",fill=(157,211,214))
    star(d,136,12,2.6,GOLD)
    return bg.convert("RGB").resize((w,h),Image.Resampling.LANCZOS)

def save_checked(image,name):
    path=OUT/name
    image.save(path,"BMP")
    data=path.read_bytes()
    sig,size,_,_,offset=struct.unpack_from("<2sIHHI",data,0)
    header_size,width,height,planes,bpp,compression=struct.unpack_from("<IiiHHI",data,14)
    assert sig==b"BM" and size==len(data) and offset==54 and header_size==40
    assert (width,height)==image.size and planes==1 and bpp==24 and compression==0
    assert len(data)==54+((width*3+3)//4)*4*height
    print(f"{path.name}: {width}x{height}, RGB24 BI_RGB, {len(data)} bytes")

def mockup(sid,head,dest):
    # Labelled concept preview; actual Windows text, button rendering, window
    # dimensions and scaling come from the standard installer.
    C=Image.new("RGB",(896*S,622*S),(228,236,237))
    d=ImageDraw.Draw(C)
    def T(pt,text,size,color,bold=False): d.text(xy(pt),text,font=F(size,bold),fill=color,anchor="lt")
    T((30,18),"NEXUS DESKTOP  /  ПРЕВЬЮ МАСТЕРА",12,(52,74,81),True)
    def panel(x,y,finish=False):
        d.rounded_rectangle(xy((x,y,x+410,y+393)),radius=dims(9),fill=(254,254,254),outline=(175,186,190),width=dims(1))
        d.rectangle(xy((x+1,y+1,x+409,y+31)),fill=(246,249,250))
        C.paste(LOGO.resize((dims(16),dims(16)),Image.Resampling.LANCZOS),xy((x+10,y+8)))
        T((x+34,y+10),"Установка Nexus Desktop",11,(48,56,60))
        T((x+387,y+10),"×",15,(72,80,84))
        C.paste(sid.resize((dims(164),dims(314)),Image.Resampling.NEAREST),xy((x+1,y+32)))
        if not finish:
            T((x+182,y+61),"Добро пожаловать",17,(27,46,52),True)
            T((x+182,y+84),"в Nexus Desktop",17,(27,46,52),True)
            lines=["Мастер установит Nexus Desktop", "на ваш компьютер.", "", "Нажмите «Далее», чтобы", "продолжить установку."]
        else:
            T((x+182,y+61),"Установка завершена",17,(27,46,52),True)
            lines=["Nexus Desktop установлен", "на вашем компьютере.","", "Нажмите «Готово», чтобы", "закрыть мастер установки."]
        for i,v in enumerate(lines): T((x+182,y+130+i*19),v,12,(55,67,70))
        if finish:
            d.rectangle(xy((x+183,y+251,x+195,y+263)),outline=(57,99,110),width=dims(1))
            line(d,[(x+186,y+257),(x+189,y+260),(x+194,y+253)],(25,114,106),1.2)
            T((x+202,y+251),"Запустить Nexus Desktop",11,(60,70,72))
        d.rectangle(xy((x+1,y+346,x+409,y+392)),fill=(244,247,247))
        d.line([xy((x+1,y+346)),xy((x+409,y+346))],fill=(210,220,220),width=dims(1))
        for bx,label in [(x+227,"Готово" if finish else "Далее >"),(x+317,"Отмена")]:
            d.rounded_rectangle(xy((bx,y+356,bx+81,y+383)),radius=dims(3),fill=(251,253,253),outline=(43,128,124) if bx==x+227 else (176,188,190),width=dims(1))
            d.text(xy((bx+40,y+369)),label,font=F(11),fill=(35,57,62),anchor="mm")
    panel(25,45,False);panel(461,45,True)
    T((25,456),"Шапка внутренних страниц",12,(52,74,81),True)
    d.rounded_rectangle(xy((25,477,435,551)),radius=dims(5),fill=(255,255,255),outline=(180,193,194),width=dims(1))
    T((37,491),"Выбор папки установки",13,(26,49,56),True)
    T((37,510),"Укажите, куда установить Nexus Desktop.",10.5,(75,95,101))
    C.paste(head.resize((150*S,57*S),Image.Resampling.NEAREST),xy((283,486)))
    T((25,578),"Концептуальный макет — не снимок Windows. Системные шрифты и элементы могут различаться.",11,(85,106,108))
    dest.parent.mkdir(parents=True,exist_ok=True)
    C.resize((896,622),Image.Resampling.LANCZOS).save(dest,"PNG")

OUT.mkdir(exist_ok=True)
side=sidebar()
head=header()
save_checked(side,"installerSidebar.bmp")
save_checked(head,"installerHeader.bmp")
# The uninstall page keeps the identity and uses a separate quiet, neutral variant.
save_checked(sidebar(uninstall=True),"uninstallerSidebar.bmp")
if args.preview:
    mockup(side,head,args.preview)
