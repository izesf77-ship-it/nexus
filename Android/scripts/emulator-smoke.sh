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
source "$(dirname "$0")/capture-ui.sh" || exit 2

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

sleep "$WAIT"

# --- collect evidence --------------------------------------------------------
adb logcat -d -v threadtime > "$OUT/emulator-logcat.txt" 2>/dev/null || true
adb logcat -d -b crash -v threadtime > "$OUT/emulator-crash.txt" 2>/dev/null || true
adb logcat -d -b events -v threadtime > "$OUT/emulator-events.txt" 2>/dev/null || true
adb shell dumpsys activity activities > "$OUT/emulator-activities.txt" 2>/dev/null || true
adb shell dumpsys window > "$OUT/emulator-window.txt" 2>/dev/null || true
# The process being alive on MainActivity is not enough: an app stuck on its
# in-app splash also passes that check. Capture the Compose accessibility tree
# (best effort) and require the session bootstrap phase marker below.
capture_ui "$OUT/emulator-ui.xml" || true

# 'Wait' re-displays the unresponsive Pixel Launcher prompt every few
# seconds and eats the next tap. Close only the stock launcher on a disposable
# Actions emulator after checking both the Android dialog and focused package.
# Never dismiss a NEXUS crash, a permission dialog or an unknown window.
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
recover_launcher "$OUT/emulator-ui.xml" welcome

PID="$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r' || true)"
echo "process pid: '${PID}'"
if [[ -z "$PID" ]]; then
    fail "process $PKG is not running ${WAIT}s after launch (it crashed or was killed)"
fi

# Resumed activity proves the first frame was reached (not just a started process).
if ! grep -Eq "(ResumedActivity|topResumedActivity).*$PKG/$ACTIVITY" "$OUT/emulator-activities.txt" "$OUT/emulator-window.txt"; then
    echo "--- resumed activities ---" >&2
    grep -E "ResumedActivity|topResumedActivity" "$OUT/emulator-activities.txt" >&2 2>/dev/null || true
    fail "$COMPONENT is not the resumed activity after ${WAIT}s"
fi

# The app's own startup lines (AndroidAppMain.onCreate / MainActivity.onCreate).
if ! grep -q "starting app" "$OUT/emulator-logcat.txt"; then
    fail "app startup log 'starting app' (AndroidAppMain.onCreate) is missing"
fi
if ! grep -q "starting activity" "$OUT/emulator-logcat.txt"; then
    fail "app startup log 'starting activity' (MainActivity.onCreate) is missing"
fi

# Session.start() must have completed: phase=signedOut means the login screen
# was reached, phase=signedIn means a cached session restored. Either proves
# the app left the splash. JNI/Rust failures before this marker fail here too.
PHASE_MARKER="$(grep -o 'session\.phase=[a-zA-Z]*' "$OUT/emulator-logcat.txt" 2>/dev/null | tail -1 || true)"
if [[ -z "$PHASE_MARKER" ]]; then
    fail "app stayed on splash: no session.phase=signedOut/signedIn marker (Session.start did not complete)"
fi
echo "session bootstrap marker: $PHASE_MARKER"
if [[ -s "$OUT/emulator-ui.xml" ]]; then
    if grep -Eq 'У меня есть recovery key|С возвращением|Войти|Имя пользователя|Ключ восстановления' "$OUT/emulator-ui.xml"; then
        echo "UI dump exposes the signed-out screen"
    elif grep -Eq 'Восстанавливаем сессию|Подключение занимает больше времени|сквозное шифрование' "$OUT/emulator-ui.xml"; then
        fail "UI is still on the in-app SplashView after ${WAIT}s (session bootstrap phase marker exists, but the view did not leave splash)"
    else
        echo "::warning::UI dump did not expose login text; phase marker is the proof (SkipUI semantics may be absent)"
    fi
fi

# --- crash / native-load failure detection ----------------------------------
CRASH_RE="FATAL EXCEPTION|UnsatisfiedLinkError|dlopen failed|cannot locate symbol|Unable to start activity ComponentInfo\\{$PKG|ANR in $PKG|>>> $PKG <<<"
# The stock emulator can log a missing OEM DRM library from the separate
# Widevine process during app launch. Keep the raw log and crash buffer intact.
awk -v ids=" $PID " '
    $3 ~ /^[0-9]+$/ && !index(ids, " " $3 " ") && $5 == "W" && $6 == "WVCdm" &&
    /oemcrypto_adapter_dynamic/ && /dlopen failed: library "liboemcrypto[.]so" not found$/ { next }
    { print }
' "$OUT/emulator-logcat.txt" > "$OUT/emulator-load-check.txt"
if grep -Eq "$CRASH_RE" "$OUT/emulator-crash.txt" "$OUT/emulator-load-check.txt" 2>/dev/null; then
    echo "--- crash evidence ---" >&2
    grep -En "$CRASH_RE" "$OUT/emulator-crash.txt" "$OUT/emulator-load-check.txt" 2>/dev/null | head -30 >&2 || true
    fail "crash or native-load failure detected after launch"
fi
if grep -Eq "am_crash.*$PKG|am_anr.*$PKG" "$OUT/emulator-events.txt" 2>/dev/null; then
    echo "--- event buffer ---" >&2
    grep -E "am_crash|am_anr" "$OUT/emulator-events.txt" | grep "$PKG" | head -20 >&2 || true
    fail "ActivityManager recorded am_crash/am_anr for $PKG"
fi

# Verify all three signed-out screens on a clean emulator. No user data or API writes.
tap_visible_label() {
    local xml="$1" label="$2" coords tap_x tap_y
    coords="$(python3 - "$xml" "$PKG" "$label" <<'PY'
import re, sys, xml.etree.ElementTree as ET
for node in ET.parse(sys.argv[1]).iter("node"):
    if node.get("package") != sys.argv[2] or node.get("text") != sys.argv[3]:
        continue
    limits = list(map(int, re.findall(r'\d+', node.get("bounds",""))))
    if len(limits) == 4:
        x, y, right, bottom = limits
        if right > x and bottom > y:
            print((x+right)//2, (y+bottom)//2)
            break
PY
)"
    [[ -n "$coords" ]] || fail "No visible button for $label"
    read -r tap_x tap_y <<< "$coords"
    adb shell input tap "$tap_x" "$tap_y" || fail "Could not tap $label"
    sleep 3
}

capture_form() {
    local screen="$1"
    capture_ui "$OUT/$screen.xml" || fail "No UI evidence for $screen"
    recover_launcher "$OUT/$screen.xml" "$screen"
    adb exec-out screencap -p > "$OUT/$screen.png"
}

# Only replay a navigation tap if a launcher dialog interrupted the tap,
# the expected page did not open, and the original control is still present.
open_form() {
    local source="$1" label="$2" target="$3" marker="$4"
    tap_visible_label "$source" "$label"
    capture_form "$target"
    if ! grep -Fq "$marker" "$OUT/$target.xml" && [[ -s "$OUT/launcher-$target-1.xml" ]]; then
        tap_visible_label "$OUT/$target.xml" "$label"
        capture_form "$target"
    fi
    grep -Fq "$marker" "$OUT/$target.xml" || fail "Could not open $target"
}

if [[ "${GITHUB_ACTIONS:-}" == "true" && "$PHASE_MARKER" == "session.phase=signedOut" ]]; then
    [[ -s "$OUT/emulator-ui.xml" ]] || fail "No UI evidence from the signed-out emulator"
    adb exec-out screencap -p > "$OUT/welcome.png"
    open_form "$OUT/emulator-ui.xml" "У меня есть recovery key" login "С возвращением"
    if grep -Fq 'Проверить сервер' "$OUT/login.xml" || grep -Fq 'Создать аккаунт' "$OUT/login.xml"; then
        fail "Unexpected secondary actions on clean sign-in"
    fi
    open_form "$OUT/login.xml" "Назад" returned "У меня есть recovery key"
    open_form "$OUT/returned.xml" "Создать аккаунт" registration "Шаг 1 из 2"
    for label in "Шаг 1 из 2" Username Email "Получить код"; do
        grep -Fq "$label" "$OUT/registration.xml" || fail "Registration control missing: $label"
    done
    if grep -Fq 'missing icon' "$OUT"/{emulator-ui,login,registration}.xml; then
        fail "Android failed to resolve an onboarding icon"
    fi
    python3 "$(dirname "$0")/check-form-bounds.py" "$OUT" || fail "clipped registration or login controls"
    echo "emulator smoke: welcome, login and registration opened"
fi

# Show positive evidence in the job log for reviewers.
grep -E "starting app|starting activity|onInit|onLaunch" "$OUT/emulator-logcat.txt" | head -10 || true
echo "emulator smoke: PASS - $COMPONENT resumed, pid $PID alive, both startup markers present, no crash"
