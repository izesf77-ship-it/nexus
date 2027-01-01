"""Only run on an isolated Android AVD with the local QA package."""
import os,json,re,subprocess as sp,time,xml.etree.ElementTree as ET
from pathlib import Path
out=Path('captures')
pkg='com.nexus.messenger.android.designqa'
def adb(*args):
    return sp.check_output(['adb',*map(str,args)],timeout=45)
def shell(*args):return adb('shell',*args).decode().strip()
assert shell('getprop','ro.kernel.qemu')=='1'
pid=shell('pidof',pkg)
assert pid
cases=[]
def check(name,value):
    print('PASS' if value else 'FAIL',name,flush=True)
    cases.append((name,bool(value)))
    (out/'results.json').write_text(json.dumps(cases,ensure_ascii=False,indent=2))
def capture(stage):
    time.sleep(2)
    assert shell('pidof',pkg)==pid, 'Process restarted'
    xml=out/(stage+'.xml')
    sp.run(['bash','-c','source Android/scripts/capture-ui.sh;capture_ui "$1"','_',str(xml)],check=True,timeout=95)
    (out/(stage+'.png')).write_bytes(adb('exec-out','screencap','-p'))
    nodes=[n.attrib for n in ET.parse(xml).iter('node') if n.get('package')==pkg]
    print(stage,[(n['text'] or n['content-desc'])[:36] for n in nodes if n['text'] or n['content-desc']][:38],flush=True)
    assert nodes,'application foreground lost in '+stage
    return nodes
def label(n):return (n['text']+' '+n['content-desc']).strip().lower()
def match(tree,term):
    return next((n for n in tree if term.lower() in label(n)),None)
def has(tree,term):return match(tree,term) is not None
def point(n):
    l,t,r,b=map(int,re.findall(r'\d+',n['bounds']))
    return (l+r)//2,(t+b)//2
def tap(n):
    assert n is not None,'missing tap target'
    shell('input','tap',*point(n))
def field(tree):return next((n for n in tree if n['class']=='android.widget.EditText'),None)
def is_list(tree):return has(tree,'только непрочитанные') or has(tree,'@username') or has(tree,'профиль орбита')
def is_chat(tree):return has(tree,'прикрепить') or has(tree,'стикеры') or has(tree,'сообщение 80') or has(tree,'в конец переписки')
def open_chat(tree):
    row=next(n for n in tree if 'орбита orbit' in label(n) and 'профиль' not in label(n))
    shell('input','tap',520,point(row)[1])
def back():shell('input','keyevent','KEYCODE_BACK')
def swipe(x,y,x1,y1,ms=380):shell('input','swipe',x,y,x1,y1,ms)
def close_ime():
    if 'mInputShown=true' in shell('dumpsys','input_method'):back()
tree=capture('01-list')
check('Inbox with seeded chat',is_list(tree) and has(tree,'орбита orbit'))
open_chat(tree)
time.sleep(5)
tree=capture('02-open')
check('Conversation opens at 80',has(tree,'сообщение 80'))

def bounds(n):return list(map(int,re.findall(r'\d+',n['bounds'])))
def measure(tree,stage):
    plus=match(tree,'прикрепить')
    inputbox=field(tree)
    print('composer bounds', [(n['text'] or n['content-desc'],n['bounds']) for n in tree if n==plus or n==inputbox])
    if not plus or not inputbox:
        check(stage+' input and plus present',False)
        return
    l,t,r,b=bounds(plus)
    x,y,u,v=bounds(inputbox)
    check(stage+' attachment remains square',r-l <= 190 and abs(r-l-(b-t)) <= 25)
    check(stage+' editor has room',u-x>330 and v-y<190)
measure(tree,'idle')
rounds=[n for n in tree if bounds(n)[2]-bounds(n)[0]>340 and 'видеосообщение' in label(n)]
if rounds:
    l,t,r,b=bounds(rounds[-1])
    timer=match(tree,'0:04')
    check('Duration centered inside play circle',timer and abs(point(timer)[0]-(r+l)//2)<5 and all((x-(r+l)/2)**2+(y-(b+t)/2)**2 < ((r-l)/2)**2 for x in bounds(timer)[::2] for y in bounds(timer)[1::2]))
    tap(rounds[-1])
else:
    node=field(tree)
    shell('input','tap',int(1080-104*int(shell('wm','density').split()[-1])/160),int(point(node)[1]-157*int(shell('wm','density').split()[-1])/160))
playing=capture('03-playing')
check('Inline view active',has(playing,'скорость воспроизведения'))
overlays=[n for n in playing if bounds(n)[2]-bounds(n)[0]>340 and 'видеосообщение' in label(n)]
check('Player and preview within 1 px',rounds and len(overlays)==2 and all(abs(x-y)<=1 for node in overlays for x,y in zip(bounds(rounds[-1]),bounds(node))))
if field(playing):tap(field(playing))
time.sleep(2)
keyboard=capture('04-keyboard')
check('IME dismissed overlay and kept final row visible',not has(keyboard,'скорость воспроизведения') and has(keyboard,'0:04'))
shell('input','text','Hello')
typed=capture('05-typed')
check('Send button on first word',any(label(n)=='отправить' for n in typed))
measure(typed,'typing')
# Keep each synthetic key burst below Android's ten second event age limit.
chunks=['one two','three four','five six','seven eight','nine ten','eleven twelve']
for chunk in chunks:
    shell('input','text','%s'+chunk.replace(' ','%s'))
expected='Hello '+' '.join(chunks)
long=capture('06-long')
check('Send button on multiline',any(label(n)=='отправить' for n in long))
check('Complete text retained on wrapped lines',field(long)['text']==expected)
check('Tail still visible with multiline field',has(long,'0:04'))
close_ime()
closed=capture('07-closed')
check('Text retained and tail restored after keyboard close',field(closed)['text']==expected and has(closed,'0:04'))
assert all(v for k,v in cases),cases
