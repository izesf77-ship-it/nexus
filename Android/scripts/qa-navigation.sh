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
adb install -g out/nexus-x86_64.apk
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
adb shell wm size 1080x2160
adb shell wm density 440
# Exercise OS gesture navigation in dark mode.
export MODE="$1"
if [[ "$MODE" == dark ]];then
  adb shell wm density 510
  adb shell cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.gestural
  adb shell cmd uimode night yes
else
  adb shell cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.threebutton
  adb shell cmd uimode night no
fi
adb shell cmd overlay list | grep navbar > "$OUT/navbar.txt" || true
adb shell am start -W -n "$pkg/nexus.android.MainActivity"
sleep 32
trap 'adb logcat -d -t 800 > captures/logcat.txt' EXIT
capture_ui "$OUT/first.xml"
recover_launcher "$OUT/first.xml" first
python3 Android/tests/chat-navigation.py
