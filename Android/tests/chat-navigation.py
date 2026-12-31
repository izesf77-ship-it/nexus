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
# System back owns edge thresholds under gestural navigation.
# Check the Nexus cancellation threshold only with OS gesture handling off.
if os.environ['MODE']=='light':
    swipe(15,1000,133,1000,340)
    tree=capture('03-short')
    check('Short edge drag stays in conversation',is_chat(tree))
    if is_list(tree):open_chat(tree);time.sleep(3)
swipe(600,510,600,1640,480)
tree=capture('04-history')
arrow=match(tree,'в конец переписки')
check('Vertical drag leaves history readable',is_chat(tree) and not has(tree,'сообщение 80'))
check('Jump button appears',arrow is not None)
if arrow:
    x,y=point(arrow)
    shell('input swipe 550 630 550 1600 150; sleep 0.06; input tap %d %d'%(x,y))
    tree=capture('05-bottom')
    check('Jump while flinging reaches 80 and clears arrow',has(tree,'сообщение 80') and not has(tree,'в конец переписки'))
swipe(14,1010,900,1010)
tree=capture('06-swipe')
check('Edge swipe from conversation returns to inbox',is_list(tree))
if not is_list(tree):
    back()
    tree=capture('06-system-return')
    check('System Back fallback',is_list(tree))
open_chat(tree)
tree=capture('07-reopen')
check('Second opening succeeds',is_chat(tree))
if field(tree):
    tap(field(tree))
    time.sleep(1.3)
    shell('input','text','hello')
    tree=capture('08-compose')
    check('Composer offers send while typing',has(tree,'отправить') and has(tree,'hello'))
    for i in range(5):shell('input','keyevent','KEYCODE_DEL')
    close_ime()
    time.sleep(1)
back()
tree=capture('09-back')
check('System Back returns to inbox',is_list(tree))
if not is_list(tree):
    back()
    tree=capture('09-back-again')
tap(field(tree))
time.sleep(1)
shell('input','text','o')
first=capture('10-first')
print('Field after first character',field(first),flush=True)
check('Input retains focus after first character',field(first)['focused']=='true')
shell('input','text','rbit')
second=capture('10-second')
print('Field after more characters',field(second),flush=True)
check('All five letters received',field(second)['text'].lower()=='orbit')
if field(second)['text'].lower()=='o':
    tap(field(second))
    time.sleep(1.0)
    shell('input','keyevent','KEYCODE_MOVE_END')
    shell('input','text','rbit')
    again=capture('10-refocus')
    print('After refocus',field(again),flush=True)
time.sleep(2)
close_ime()
tree=capture('10-search')
check('Unified results show local people and messages',has(tree,'чаты и люди') and has(tree,'из всех чатов') and has(tree,'письмо'))
if has(tree,'из всех чатов'):
    tap(match(tree,'из всех чатов'))
    tree=capture('11-scope')
    tap(match(tree,'личные'))
    tree=capture('12-direct')
    check('Direct filter retains peer and removes other hits',has(tree,'письмо') and not has(tree,'заметка группы') and not has(tree,'сохранено'))
if has(tree,'письмо'):
    tap(match(tree,'письмо'))
    time.sleep(2)
    tree=capture('13-match')
    check('Search targets row 31',is_chat(tree) and has(tree,'письмо') and not has(tree,'сообщение 80'))
    swipe(18,1000,900,1000)
    tree=capture('14-return')
    check('Edge swipe restores search and query',has(tree,'письмо') and has(tree,'чаты и люди') and field(tree)['text'].lower()=='orbit')
    if is_chat(tree):
        back()
        tree=capture('14-system')
if has(tree,'закрыть поиск'):
    tap(match(tree,'закрыть поиск'))
    tree=capture('15-clear')
    check('Clear search restores inbox',is_list(tree))
if is_list(tree):
    tap(field(tree))
    time.sleep(1.0)
    shell('input','text','orbit')
    time.sleep(1)
    close_ime()
    tree=capture('15-rapid')
    check('Rapid typing preserves the complete query',field(tree)['text'].lower()=='orbit')
    if has(tree,'закрыть поиск'):
        tap(match(tree,'закрыть поиск'))
        tree=capture('15-cleared')
    for i,tab in enumerate(['Настройки','Профиль','Новости','Чаты']):
        targets=[n for n in tree if tab.lower() in label(n) and point(n)[1]>1620]
        if targets:
            tap(targets[-1])
            tree=capture('16-tab-'+str(i))
            check('Tab '+tab+' is responsive',bool(tree) and (is_list(tree) if i==3 else not is_list(tree)))
        else:check('Tab '+tab+' reachable',False)
check('Process survived all interactions',shell('pidof',pkg)==pid)
assert all(ok for _,ok in cases),cases
