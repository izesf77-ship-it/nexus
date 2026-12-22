#!/usr/bin/env bash
#
# Launch the release APK on a real Android emulator and fail if it does not
# reach its first activity.
#
# The stage-16 / build-9 APK installed but never launched: libNexusAndroid.so
# referenced 282 symbols of NexusCore/NexusCallCore that were not linked, so
# the dynamic linker aborted the process inside Application.onCreate before the
# first frame. No static check replaces actually launching the APK, so the CI
# workflow runs this script on an x86_64 emulator (KVM) after building the
# universal APK.
#
# It proves: install works, the process starts and stays alive, MainActivity is
# the resumed activity, the app's own startup log lines appear, and neither an
# AndroidRuntime crash nor a native-linker failure is logged. It does NOT prove
# login, MLS or calls - those need the live backend and two devices.
#
# Usage:
#   bash Android/scripts/emulator-smoke.sh out/nexus-android-*-universal.apk
# Environment:
#   SMOKE_OUT   directory for logs (default: .)
#   SMOKE_WAIT  seconds to let the app start before checks (default: 20)
#   ANDROID_SERIAL / adb already configured by the emulator runner
set -uo pipefail

PKG="com.nexus.messenger.android"
ACTIVITY="nexus.android.MainActivity"
COMPONENT="$PKG/$ACTIVITY"
OUT="${SMOKE_OUT:-.}"
WAIT="${SMOKE_WAIT:-20}"
mkdir -p "$OUT"

APK="${1:-}"
if [[ -z "$APK" ]]; then
    # preflight: the glob may not have been expanded if no file matched
    APK=$(ls -1 out/nexus-android-*-universal.apk 2>/dev/null | head -1 || true)
fi
if [[ -z "$APK" || ! -f "$APK" ]]; then
    echo "::error::emulator-smoke: universal APK not found (arg='${1:-}')" >&2
    exit 2
fi
echo "APK: $APK ($(du -h "$APK" | cut -f1))"

fail() {
    echo "::error::$*" >&2
    echo "--- last 80 logcat lines ---" >&2
    tail -80 "$OUT/emulator-logcat.txt" 2>/dev/null >&2 || true
    echo "--- crash buffer (tail) ---" >&2
    tail -80 "$OUT/emulator-crash.txt" 2>/dev/null >&2 || true
    exit 1
}

# --- wait for the emulator ---------------------------------------------------
echo "waiting for device..."
adb wait-for-device
BOOTED=0
for _ in $(seq 1 120); do
    if [[ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == "1" ]]; then
        BOOTED=1
        break
    fi
    sleep 2
done
if [[ "$BOOTED" != "1" ]]; then
    fail "emulator did not finish booting (sys.boot_completed != 1); cannot validate launch"
fi
echo "emulator booted: API $(adb shell getprop ro.build.version.sdk | tr -d '\r') $(adb shell getprop ro.product.cpu.abi | tr -d '\r')"

# Unlock the screen so MainActivity can be resumed.
adb shell input keyevent 82 >/dev/null 2>&1 || true
adb shell wm dismiss-keyguard >/dev/null 2>&1 || true
adb shell svc power stayon true >/dev/null 2>&1 || true

# --- install -----------------------------------------------------------------
adb uninstall "$PKG" >/dev/null 2>&1 || true
if ! adb install -r "$APK" > "$OUT/emulator-install.txt" 2>&1; then
    cat "$OUT/emulator-install.txt" >&2
    # A partial install (e.g. bad signature or minSdk mismatch) is a launch blocker too.
    fail "adb install failed"
fi
cat "$OUT/emulator-install.txt"
# `adb install` returning Success is normally synchronous, but on a freshly
# booted API 34 image the package can take a moment to appear in `pm list`
# (and incremental/streamed installs commit asynchronously). Wait briefly and
# use `pm path`, which is authoritative for the current user.
INSTALLED=0
for _ in $(seq 1 20); do
    if adb shell pm path "$PKG" 2>/dev/null | tr -d '\r' | grep -q '^package:'; then
        INSTALLED=1
        break
    fi
    sleep 1
done
if [[ "$INSTALLED" != "1" ]]; then
    echo "--- pm list (nexus) ---" >&2
    adb shell pm list packages 2>&1 | tr -d '\r' | grep -i nexus >&2 || true
    echo "--- pm path ---" >&2
    adb shell pm path "$PKG" 2>&1 >&2 || true
    fail "package $PKG is not installed after adb install"
fi

# --- launch ------------------------------------------------------------------
adb logcat -c 2>/dev/null || true
adb logcat -b crash -c 2>/dev/null || true
adb logcat -b events -c 2>/dev/null || true

echo "starting $COMPONENT ..."
adb shell am start -W -n "$COMPONENT" > "$OUT/emulator-start.txt" 2>&1 || true
cat "$OUT/emulator-start.txt"
if ! grep -q "Status: ok" "$OUT/emulator-start.txt"; then
    fail "am start -W did not report Status: ok (activity could not be started)"
fi
if ! grep -q "$COMPONENT" "$OUT/emulator-start.txt"; then
    fail "am start -W did not resolve to $COMPONENT"
fi

wait_for_launcher() {
    local xml="$1" stage="$2" attempt wait_coords tap_x tap_y
    [[ "${GITHUB_ACTIONS:-}" == "true" && -s "$xml" ]] || return 0
    for attempt in 1 2; do
        wait_coords="$(python3 - "$xml" <<'PY'
import re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1])
if any(n.get("resource-id") == "android:id/alertTitle" and n.get("package") == "android"
       and n.get("text") == "Pixel Launcher isn't responding" for n in root.iter("node")):
    for n in root.iter("node"):
        if n.get("resource-id") == "android:id/aerr_close" and n.get("package") == "android":
            left, top, right, bottom = map(int, re.findall(r'\d+', n.get("bounds","")))
            print((left+right)//2, (top+bottom)//2)
            break
PY
)"
        [[ -n "$wait_coords" ]] || break
        cp "$xml" "$OUT/launcher-$stage-$attempt.xml"
        read -r tap_x tap_y <<< "$wait_coords"
        adb shell input tap "$tap_x" "$tap_y"
        sleep 2
        adb shell uiautomator dump /sdcard/nexus-ui.xml >/dev/null
        adb pull /sdcard/nexus-ui.xml "$xml" >/dev/null
    done
}

set -e
tap_text() {
    local point
    point=$(python3 - "$OUT/$1.xml" "$2" <<'PY'
import re,sys,xml.etree.ElementTree as ET
for n in ET.parse(sys.argv[1]).iter("node"):
    if sys.argv[2] in [n.get('text'),n.get('content-desc')]:
        a,b,c,d=map(int,re.findall(r'\d+',n.get("bounds","")))
        print((a+c)//2,(b+d)//2)
        break
else: sys.exit(1)
PY
)
    adb shell input tap $point
}

for step in 0 1 2 3 8 9 10 11 12 13 14 15 16 17 18 19 20 21 23 24 25 26 27 28 22 4; do
    for attempt in {1..100}; do
        adb logcat -d -v brief > "$OUT/simulator.log"
        if grep -Fq "fixture.step=$step" "$OUT/simulator.log"; then break; fi
        sleep 0.6
    done
    grep -F "fixture.step=$step" "$OUT/simulator.log" || fail "No screen $step"
    sleep 2
    if [[ "$step" == 27 ]]; then sleep 2; fi
    adb exec-out screencap -p > "$OUT/pre$step.png"
    adb shell uiautomator dump /sdcard/page.xml >/dev/null || true
    adb pull /sdcard/page.xml "$OUT/$step.xml" >/dev/null || true
    wait_for_launcher "$OUT/$step.xml" "$step"
    adb exec-out screencap -p > "$OUT/$step.png"
    adb shell pidof "$PKG" || fail "Process stopped"
    if [[ "$step" == 27 ]]; then
        tap_text 27 "Воспроизвести видео" || fail "No feed video"
        sleep 3
        adb exec-out screencap -p > "$OUT/movie.png"
        adb shell dumpsys activity activities | grep -q VideoNotePlayerActivity || fail "Player did not open"
        adb shell input keyevent 4
    fi
    if [[ "$step" == 21 ]]; then
        tap_text 21 "Действия с темами"
        sleep 1
        adb exec-out screencap -p > "$OUT/theme-menu.png"
        adb shell uiautomator dump /sdcard/page.xml >/dev/null || true
        adb pull /sdcard/page.xml "$OUT/theme-menu.xml" >/dev/null || true
        if grep -Fq 'Создать тему' "$OUT/theme-menu.xml"; then
            tap_text theme-menu "Создать тему"
            sleep 2
            adb exec-out screencap -p > "$OUT/draft.png"
            adb shell uiautomator dump /sdcard/page.xml >/dev/null || true
            adb pull /sdcard/page.xml "$OUT/draft.xml" >/dev/null || true
        fi
    fi
    if [[ "$step" == 8 ]]; then
        adb shell input swipe 500 1700 500 440 500
        sleep 1
        adb exec-out screencap -p > "$OUT/scrolled.png"
        adb shell uiautomator dump /sdcard/page.xml >/dev/null || true
        adb pull /sdcard/page.xml "$OUT/scrolled.xml" >/dev/null || true
    fi
    if [[ "$step" == 3 ]]; then
        cp "$OUT/3.png" "$OUT/viewer.png"
        cp "$OUT/3.xml" "$OUT/viewer.xml"
        python3 - "$OUT/3.xml" <<'PY2'
import re,sys,xml.etree.ElementTree as ET,subprocess
for n in ET.parse(sys.argv[1]).iter("node"):
    if 'Сохранить фото' in [n.get('text'),n.get('content-desc')]:
        a,b,c,d=map(int,re.findall(r'\d+',n.get("bounds","")))
        subprocess.run(["adb","shell","input","tap",str((a+c)//2),str((b+d)//2)])
        break
PY2
        sleep 1
        adb shell input tap 540 1150
        adb shell input tap 540 1150
        sleep 2
        adb exec-out screencap -p > "$OUT/zoom.png"
        adb shell ls /sdcard/Pictures/NEXUS/ > "$OUT/saved.txt" || true
    fi
done

if grep -q 'Unable to find system image named:' "$OUT/simulator.log"; then
    grep 'Unable to find system image named:' "$OUT/simulator.log" | sort -u
    fail "Missing vector icons"
fi
snap() {
    sleep 4
    adb exec-out screencap -p > "$OUT/$1.png"
    adb shell uiautomator dump /sdcard/page.xml >/dev/null || true
    adb pull /sdcard/page.xml "$OUT/$1.xml" >/dev/null || true
    adb logcat -d -v brief > "$OUT/simulator.log"
}
cp "$OUT/4.png" "$OUT/panel.png"
cp "$OUT/4.xml" "$OUT/panel.xml"
tap_text panel Файл
snap 3
if ! grep -q 'Маршрут встречи.txt' "$OUT/3.xml"; then snap 3; fi
if grep -q "Маршрут встречи.txt" "$OUT/3.xml"; then adb shell input keyevent KEYCODE_BACK; fi
snap 4
if ! grep -q 'Файл' "$OUT/4.xml"; then
    tap_text 4 Прикрепить
    snap 5
    tap_text 5 Фото
else
    tap_text 4 Фото
fi
snap 6
if ! grep -q 'Подпись будет' "$OUT/6.xml"; then snap 6; fi
adb shell input swipe 800 950 200 950 400
snap 7
grep -q 'Открыть чат' "$OUT/0.xml" || fail "No preview"
grep -q 'Видео' "$OUT/1.xml" || fail "No video button"
grep -q 'Маршрут встречи.txt' "$OUT/3.xml" || fail "No document review"
grep -q 'Встреча в субботу' "$OUT/3.xml" || fail "No prefill"
grep -q 'Подпись будет' "$OUT/6.xml" || fail "No gallery review"
grep -q 'Встреча.mp4' "$OUT/7.xml" || fail "No video preview"

grep -q 'Вложения из этой переписки' "$OUT/8.xml" || fail "No media library"
grep -q NEXUS "$OUT/saved.txt" || fail "Photo not saved"

python3 - "$OUT/scrolled.xml" <<'PY2'
import sys, re, xml.etree.ElementTree as ET
nodes = list(ET.parse(sys.argv[1]).iter("node"))
for label in ["Маршрут встречи.txt","Демо.mp3","Голосовое сообщение","https://example.org"]:
    matches = [n for n in nodes if label in n.get("text", "") or label in n.get("content-desc", "")]
    assert matches, label
    bounds = [int(x) for x in re.findall(r'\d+', matches[0].get('bounds',''))]
    print("Library", label, bounds)
    assert bounds[3] - bounds[1] > 22, label
PY2
grep -q 'Избранное' "$OUT/9.xml" || fail "No saved chat"
grep -q 'Ответить' "$OUT/12.xml" || fail "No message actions"
grep -q 'Повторить' "$OUT/13.xml" || fail "No retry"
grep -q 'Начните разговор' "$OUT/14.xml" || fail "No empty conversation"

grep -q 'Установить тему' "$OUT/15.xml" || fail "No theme preview"
grep -q 'QR-код темы' "$OUT/16.xml" || fail "No theme QR"

for label in 'Стикеры' 'Видеосообщение' 'Голосовое сообщение' 'Эмодзи'; do
    grep -Fq "$label" "$OUT/17.xml" || fail "No $label in empty composer"
done
grep -Fq 'Код отправлен на' "$OUT/22.xml" || fail "No OTP address"
grep -Fq 'Эмодзи' "$OUT/panel.xml" || fail "No emoji shortcut"

grep -Fq 'Моя тема' "$OUT/draft.xml" || fail "No new draft"
grep -Fq 'Ответить' "$OUT/23.xml" || fail "No incoming call actions"
grep -Fq 'Завершить' "$OUT/24.xml" || fail "No active call actions"
grep -Fq 'Отправить код' "$OUT/25.xml" || fail "No email form"
grep -Fq 'Новый аккаунт' "$OUT/26.xml" || fail "No account status"
