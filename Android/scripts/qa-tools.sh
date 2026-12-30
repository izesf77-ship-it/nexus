set -eu
mkdir -p captures
pkg=com.nexus.messenger.android.designqa
adb install out/nexus-x86_64.apk
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
adb shell wm size 1080x2160
adb shell wm density 440
adb shell am start -W -n "$pkg/nexus.android.MainActivity"
sleep 9
trap 'adb logcat -d -t 350 > captures/logcat.txt' EXIT
for n in $(seq 0 19); do
  if [ "$n" = 10 ]; then
      adb shell wm density 540
      adb shell cmd uimode night yes
      adb shell settings put system font_scale 1.15
      sleep 5
  fi
  for try in $(seq 1 5); do
    sleep 2
    adb shell uiautomator dump /sdcard/page.xml >/dev/null || continue
    adb pull /sdcard/page.xml captures/page-$n.xml >/dev/null
    point=$(python3 - "$n" <<'PY'
import re,sys,xml.etree.ElementTree as ET
for v in ET.parse("captures/page-"+sys.argv[1]+".xml").iter("node"):
    if "QA-"+sys.argv[1] in (v.get("text"),v.get("content-desc")):
        x,y,a,b=map(int,re.findall(r'\d+',v.get("bounds")))
        print((x+a)//2,(y+b)//2)
        break
PY
)
    if [ -n "$point" ]; then break;fi
  done
  if [ "$n" = 0 ]; then
    # The fixture seeds its folders after the first frame. Compare compositor output
    # with accessibility and exercise all three tabs before capturing the return.
    sleep 6
    adb exec-out screencap -p > captures/folders-initial.png
    for target in 1 2 0; do
      x=$((215+target*325))
      adb shell input tap "$x" 490
      sleep 3
      adb exec-out screencap -p > "captures/tap-$target.png"
      adb shell uiautomator dump /sdcard/menu.xml >/dev/null
      adb pull /sdcard/menu.xml "captures/tap-$target.xml" >/dev/null
    done
  fi
  sleep 2
  adb exec-out screencap -p > captures/page-$n.png
  test -n "$point"
  adb shell input tap $point
done
