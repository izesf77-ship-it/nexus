set -eu
source Android/scripts/capture-ui.sh
mkdir -p captures
pkg=nexus.android.cameratest
sleep 55
adb logcat -c
adb logcat -v threadtime ActivityTaskManager:I ActivityManager:I AndroidRuntime:E Recorder:D Transformer:V ExoPlayerImplInternal:E MediaCodec:E VideoEncoder:E Camera2CameraImpl:I WindowManager:W "*:S" > captures/lifecycle.txt &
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
read x y <<< "$(button captures/chat.xml 'Видеосообщение')"
adb shell input swipe $x $y $x $((y-600)) 4300
sleep 1
snap front
tap front "Переключить камеру"
sleep 6
snap back
tap back "Пауза"
sleep 1
snap pause
tap pause "Переключить камеру"
sleep 10
snap selfie
tap selfie "Продолжить"
sleep 6
snap resumed
tap resumed "Завершить запись"
for n in {1..14}; do
    sleep 3
    snap review
    grep -q "Отправить видеосообщение" captures/review.xml && break
    adb shell pidof "$pkg" >/dev/null || break
done
button captures/review.xml "Отправить видеосообщение"
path=$(adb shell run-as "$pkg" ls cache | tr -d '\r' | grep -E '^video-note-[0-9]+\.mp4$')
test "$(echo "$path"|wc -l)" = 1
adb exec-out run-as "$pkg" cat "cache/$path" > captures/round.mp4
tap review 'Удалить запись'
sleep 1
snap discarded
adb shell input swipe $x $y $x $((y-600)) 4000
sleep 1
snap again
tap again "Переключить камеру"
adb shell input keyevent 4
sleep 3
snap cancelled
button captures/cancelled.xml 'Видеосообщение'
if adb shell run-as "$pkg" ls cache | grep -Eq "^(round-part|video-note)-"; then exit 1;fi

# Let go immediately after a flip. The existing take must still reach review.
adb shell input swipe $x $y $x $((y-600)) 4700
sleep 2
snap both
flip=$(button captures/both.xml 'Переключить камеру')
stop=$(button captures/both.xml 'Завершить запись')
adb shell "input tap $flip; input tap $stop"
for n in {1..12}; do
    sleep 3
    snap end
    grep -q "Отправить видеосообщение" captures/end.xml && break
done
button captures/end.xml "Отправить видеосообщение"
tap end 'Удалить запись'
sleep 1
# One standard take without a flip should also reach review.
adb shell input swipe $x $y $x $y 5000
sleep 3
snap single
button captures/single.xml "Отправить видеосообщение"
tap single 'Удалить запись'
sleep 2
if adb shell run-as "$pkg" ls cache | grep -Eq "^(round-part|video-note)-"; then exit 1;fi
