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
for lens in front back; do
    f=captures/$lens
    adb exec-out screencap -p > "$f-live.png"
    capture_ui "$f.xml"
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
