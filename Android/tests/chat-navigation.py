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
def shutter(tree):
    node=next((n for n in tree if n.get('content-desc','').lower()=='видеосообщение'),None)
    assert node, 'Missing shutter'
    return point(node)
def press(tree,lock=False):
    x,y=shutter(tree)
    child=sp.Popen(['adb','shell','input','swipe',str(x),str(y),str(x),str(y-560 if lock else y),'10500'])
    time.sleep(5)
    (out/('locked.png' if lock else 'hold.png')).write_bytes(adb('exec-out','screencap','-p'))
    assert child.wait()==0
press(tree)
time.sleep(3)
tree=capture('03-released')
assert has(tree,'отправить видеосообщение'), 'No recording after one hold'
check('One touch from composer through review',True)
tap(match(tree,'включить звук'))
tree=capture('04-sound')
check('Review sound',has(tree,'выключить звук'))
tap(match(tree,'удалить запись'))
tree=capture('05-discard')
assert is_chat(tree) and not has(tree,'отправить видеосообщение')
press(tree,True)
tree=capture('06-locked')
assert has(tree,'пауза'), 'Recording not locked'
tap(match(tree,'пауза'))
tree=capture('07-paused')
assert has(tree,'продолжить')
tap(match(tree,'продолжить'))
tree=capture('08-resumed')
assert has(tree,'пауза')
tap(match(tree,'отмена'))
tree=capture('09-cancel')
check('Lock, pause, resume, cancel',is_chat(tree) and not has(tree,'пауза'))
x,y=shutter(tree)
swipe(x,y,x-550,y,4000)
tree=capture('10-swipe-cancel')
check('Left swipe cancels without sending',is_chat(tree) and not has(tree,'отправить видеосообщение') and has(tree,'сообщение 80'))
assert all(v for k,v in cases)
