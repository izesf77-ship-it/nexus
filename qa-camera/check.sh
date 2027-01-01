set -eu
source Android/scripts/capture-ui.sh
mkdir -p captures
pkg=nexus.android.cameratest
sleep 55
adb logcat -c
adb logcat -v threadtime ActivityTaskManager:I ActivityManager:I AndroidRuntime:E NexusLiveKitSession:D NexusLiveKitService:D NexusLiveKitE2EE:D libc:F DEBUG:F Recorder:D Transformer:V ExoPlayerImplInternal:E MediaCodec:E VideoEncoder:E Camera2CameraImpl:I WindowManager:W "*:S" > captures/lifecycle.txt &
logpid=$!
trap 'kill "$logpid" || true' EXIT
adb install qa-camera/build/outputs/apk/debug/*.apk
adb shell am start -W -n "$pkg/nexus.android.Launch"
sleep 9
button() {
    python3 - "$1" "$2" <<'PY'
import re,sys,xml.etree.ElementTree as ET
node=ET.parse(sys.argv[1]).find('.//node[@content-desc="'+sys.argv[2]+'"]')
assert node is not None and node.get("enabled")=="true", sys.argv[2]
a,b,c,d=map(int,re.findall(r'\d+',node.get("bounds")))
print((a+c)//2,(b+d)//2)
PY
}
OUT=captures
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

snap() {
    adb exec-out screencap -p > "captures/$1.png"
    capture_ui "captures/$1.xml"
}
tap() {
    local xy
    xy=$(button "captures/$1.xml" "$2")
    adb shell input tap $xy
}
snap chat
recover_launcher captures/chat.xml chat
adb shell input tap 540 980
sleep 3
snap refuse
xy=$(python3 - <<'PY2'
import re,xml.etree.ElementTree as ET
for v in ET.parse("captures/refuse.xml").iter("node"):
    if v.get("resource-id","").endswith("/permission_deny_button"):
        a,b,c,d=map(int,re.findall(r'\d+',v.get("bounds")))
        print((a+c)//2,(b+d)//2)
        break
PY2
)
test -n "$xy"
adb shell input tap $xy
sleep 2
snap denied
if grep -q '/permission_deny_button' captures/denied.xml;then adb shell input tap $xy; fi
sleep 3
snap refused
grep -qi 'answer' captures/refused.xml
adb shell input tap 540 980
pid=$(adb shell pidof "$pkg"|tr -d '\r')
for n in 1 2 3 4; do
    sleep 2
    snap step$n
    xy=$(python3 - "captures/step$n.xml" <<'PY'
import re,sys,xml.etree.ElementTree as ET
for v in ET.parse(sys.argv[1]).iter('node'):
    if 'permissioncontroller' in v.get('package','') and v.get('resource-id','').split('/')[-1] in ['permission_allow_foreground_only_button','permission_allow_button']:
        a,b,c,d=map(int,re.findall(r'\d+',v.get('bounds')))
        print((a+c)//2,(b+d)//2)
        break
PY
)
    [[ -n "$xy" ]] || break
    adb shell input tap $xy
done
sleep 8
snap end
test "$(adb shell pidof "$pkg"|tr -d '\r')" = "$pid"
adb shell dumpsys package "$pkg" | grep -E 'android[.]permission[.](RECORD_AUDIO|CAMERA): granted=true' | tee captures/granted.txt
test "$(wc -l < captures/granted.txt)" = 2
if grep -Ei 'FATAL EXCEPTION|Fatal signal|UnsatisfiedLinkError|provider failed|WebRTC initialization failed|E2EE setup failed' captures/lifecycle.txt; then exit 1; fi
grep -qi 'answer' captures/end.xml
grep -iE 'connect failed|Connection refused|SDK_READY' captures/lifecycle.txt
