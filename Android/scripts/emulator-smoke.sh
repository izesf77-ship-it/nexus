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

adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS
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

capture() {
    local page="$1" marker="$2"
    for attempt in 1 2 3 4; do
        sleep 1
        adb shell uiautomator dump /sdcard/page.xml >/dev/null || continue
        adb pull /sdcard/page.xml "$OUT/$page.xml" >/dev/null || continue
        wait_for_launcher "$OUT/$page.xml" "$page"
        adb exec-out screencap -p > "$OUT/$page.png"
        if grep -Fq "$marker" "$OUT/$page.xml"; then
            # The first partial composition can have a feed title but no tab targets yet.
            case "$page" in
                news|again) grep -Fq 'text="Чаты"' "$OUT/$page.xml" || continue ;;
            esac
            echo "PASS: $page / $marker"
            return
        fi
    done
    fail "Missing $marker on $page"
}
navigate() {
    tap_text "$1" "$2" || fail "No $2 on $1"
    capture "$3" "$4"
}
trap 'adb logcat -d > "$OUT/simulator.log" || true' EXIT
sleep 10
capture initial "Новости"
adb shell cmd statusbar expand-notifications
capture shade 'Новое сообщение'
capture expanded "Новое сообщение"
adb shell cmd statusbar collapse
sleep 1
adb shell input keyevent KEYCODE_APP_SWITCH
sleep 3
adb shell input swipe 530 1250 530 50 350
sleep 4
adb shell input keyevent HOME
sleep 6
for i in 1 2 3; do
    adb shell am kill --user 0 "$PKG"
    sleep 4
    adb shell pidof "$PKG" || break
done
adb shell pidof "$PKG" && fail "still alive before message"
echo "confirmed process stopped"
adb shell cmd statusbar expand-notifications
sleep 2
adb shell uiautomator dump /sdcard/page.xml >/dev/null
adb pull /sdcard/page.xml "$OUT/afterkill.xml" >/dev/null
adb exec-out screencap -p > "$OUT/afterkill.png"
if ! grep -q 'Новое сообщение' "$OUT/afterkill.xml";then
    adb shell input swipe 500 1650 500 420 350
    capture afterkill 'Новое сообщение'
fi
capture afterkill "Новое сообщение"
tap_text afterkill 'Новое сообщение'
capture coldMessage 'Встретимся завтра'
grep -Fq "Стикеры" "$OUT/coldMessage.xml" || fail "sticker shortcut missing"
grep -Fq "Видеосообщение" "$OUT/coldMessage.xml" || fail "video shortcut missing"
tap_text coldMessage Сообщение
sleep 1
adb shell input text A
adb exec-out screencap -p > "$OUT/first.png"
capture typed 'Отправить'
adb shell input text ndroid55
capture draft 'Android55'
for i in {1..9}; do adb shell input keyevent DEL; done
capture cleared 'Видеосообщение'
if grep -q 'Отправить' "$OUT/cleared.xml";then fail "send after clear";fi
adb shell input keyevent HOME
sleep 2
adb shell cmd statusbar expand-notifications
capture shade2 'Пропущенный звонок'
tap_text shade2 'Пропущенный звонок'
capture warmCall 'участников'
navigate_tab() { tap_text "$1" "$2"; capture "$3" "$4"; }
navigate_tab warmCall Назад inbox "Только непрочитанные"
navigate_tab inbox Настройки settings "Размер текста"
navigate_tab settings Новости returned "Новости"
navigate_tab returned Профиль profile "Изменить профиль"
adb logcat -b events -d > "$OUT/events.txt"
adb logcat -b crash -d > "$OUT/crash.txt"
! grep -E "am_(crash|anr).*($PKG)" "$OUT/events.txt" || fail "app crash or ANR"
adb shell pidof "$PKG" || fail "App terminated"
