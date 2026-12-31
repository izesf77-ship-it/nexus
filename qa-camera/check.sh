set -eu
source Android/scripts/capture-ui.sh
mkdir -p captures
pkg=nexus.android.cameratest
sleep 55
adb logcat -c
adb logcat -v threadtime ActivityTaskManager:I ActivityManager:I AndroidRuntime:E Recorder:D Camera2CameraImpl:I WindowManager:W "*:S" > captures/lifecycle.txt &
logpid=$!
trap 'kill "$logpid" || true' EXIT
adb install -g qa-camera/build/outputs/apk/debug/*.apk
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

for lens in front back; do
    f=captures/$lens
    adb exec-out screencap -p > "$f-live.png"
    capture_ui "$f.xml"
    recover_launcher "$f.xml" "$lens"
    if [[ $lens == front ]]; then xy=$(button "$f.xml" "Видеосообщение"); else xy=$(button "$f.xml" "Записать видеосообщение"); fi
    adb shell input swipe $xy $xy 9800 &
    pid=$!
    sleep 5
    adb exec-out screencap -p > "$f-recording.png"
    wait $pid
    sleep 5
    adb exec-out screencap -p > "$f-review.png"
    capture_ui "$f-review.xml"
    button "$f-review.xml" 'Отправить видеосообщение'
    path=$(adb shell run-as "$pkg" ls cache | tr -d '\r' | grep -E '^video-note-[0-9]+\.mp4$')
    adb exec-out run-as "$pkg" cat "cache/$path" > "$f.mp4"
    test "$(stat -c%s "$f.mp4")" -gt 1000
    if [[ $lens == front ]]; then
        xy=$(button "$f-review.xml" 'Переснять видео')
        adb shell input tap $xy
        sleep 5
        capture_ui captures/retake.xml
        xy=$(button captures/retake.xml 'Переключить камеру')
        adb shell input tap $xy
        sleep 6
    fi
done
xy=$(button captures/back-review.xml 'Удалить запись')
adb shell input tap $xy
sleep 2
capture_ui captures/discard.xml
read x y <<< "$(button captures/discard.xml 'Видеосообщение')"
adb shell input swipe $x $y $x $((y-600)) 5500
sleep 2
adb exec-out screencap -p > captures/locked.png
capture_ui captures/locked.xml
xy=$(button captures/locked.xml 'Пауза')
adb shell input tap $xy
sleep 1
capture_ui captures/paused.xml
xy=$(button captures/paused.xml 'Продолжить')
adb shell input tap $xy
sleep 2
adb shell input keyevent 4
sleep 2
adb shell input swipe $x $y $((x-550)) $y 4000
sleep 2
capture_ui captures/cancelled.xml
button captures/cancelled.xml 'Видеосообщение'
if adb shell run-as "$pkg" ls cache | grep -q '^video-note-'; then exit 1;fi
