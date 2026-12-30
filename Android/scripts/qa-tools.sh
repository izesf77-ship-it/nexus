set -eu
mkdir -p captures
OUT=captures
source Android/scripts/capture-ui.sh
fail() { echo "$1"; exit 1; }
recover_launcher() {
    local xml="$1" stage="$2" attempt close_coords tap_x tap_y
    [[ "${GITHUB_ACTIONS:-}" == "true" && -s "$xml" ]] || return 0
    [[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || return 0
    for attempt in 1 2; do
        close_coords="$(python3 - "$xml" <<'PY'
import re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1])
if any(n.get("resource-id") == "android:id/alertTitle" and n.get("package") == "android"
       and n.get("text") == "Pixel Launcher isn't responding" for n in root.iter("node")):
    for n in root.iter("node"):
        if (n.get("resource-id") == "android:id/aerr_close" and n.get("package") == "android"
                and n.get("text") == "Close app" and n.get("enabled") == "true"):
            left, top, right, bottom = map(int, re.findall(r'\d+', n.get("bounds","")))
            print((left+right)//2, (top+bottom)//2)
            break
PY
)"
        [[ -n "$close_coords" ]] || break
        adb shell dumpsys window | grep -E 'mCurrentFocus=.*Application Not Responding: com[.]google[.]android[.]apps[.]nexuslauncher[}]' >/dev/null ||
            fail "Unconfirmed launcher dialog, refusing to tap"
        cp "$xml" "$OUT/launcher-$stage-$attempt.xml"
        read -r tap_x tap_y <<< "$close_coords"
        adb shell input tap "$tap_x" "$tap_y"
        sleep 2
        capture_ui "$xml" || fail "Could not inspect $stage after launcher recovery"
    done
}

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
    capture_ui "captures/page-$n.xml" || continue
    recover_launcher "captures/page-$n.xml" "page-$n"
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
  test -n "$point"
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
      capture_ui "captures/tap-$target.xml"
    done
  fi
  sleep 2
  adb exec-out screencap -p > captures/page-$n.png
  test -n "$point"
  adb shell input tap $point
done
