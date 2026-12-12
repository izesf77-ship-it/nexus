#!/usr/bin/env bash
#
# Проверяет, что Android-APK действительно содержит LiveKit Android SDK,
# WebRTC/FFI native-библиотеки и нужные разрешения, и что arm64-сборка не
# разъехалась на другие ABI.
#
# Использование:
#   bash Android/scripts/verify-livekit-apk.sh path/to/app-release.apk
#
# Ожидаемое место вызова — шаг "Verify APK" в .github/workflows/android-apk.yml
# (после того как найден APK_PATH):
#   bash Android/scripts/verify-livekit-apk.sh "$APK_PATH"
#
set -euo pipefail

APK="${1:-}"
if [[ -z "$APK" || ! -f "$APK" ]]; then
    echo "usage: $0 path/to/app.apk" >&2
    exit 2
fi

fail() {
    echo "::error::$*" >&2
    exit 1
}

LIST="$(mktemp)"
trap 'rm -f "$LIST"' EXIT
unzip -l "$APK" >"$LIST"

# --- native libraries -------------------------------------------------------
REQUIRED_LIBS=(
    "lib/arm64-v8a/libnexus_crypto.so"
    "lib/arm64-v8a/liblkjingle_peerconnection_so.so"
    "lib/arm64-v8a/liblivekit_ffi.so"
)
for lib in "${REQUIRED_LIBS[@]}"; do
    grep -q " $lib\$" "$LIST" || fail "missing native library in APK: $lib"
    echo "ok native: $lib"
done

# --- только arm64 -----------------------------------------------------------
if grep -E '^ *[0-9]+ +[0-9-]+ +[0-9:]+ +lib/(armeabi-v7a|x86|x86_64)/' "$LIST" >/dev/null; then
    grep -E '^ *[0-9]+ +[0-9-]+ +[0-9:]+ +lib/(armeabi-v7a|x86|x86_64)/' "$LIST" >&2
    fail "APK contains non-arm64 native libraries; expected arm64-v8a only"
fi
echo "ok abi: arm64-v8a only"

# --- dex classes ------------------------------------------------------------
found_livekit=0
for dex in $(unzip -Z1 "$APK" | grep -E '^classes[0-9]*\.dex$'); do
    if unzip -p "$APK" "$dex" | strings | grep -q 'io/livekit/android/LiveKit'; then
        found_livekit=1
        echo "ok dex: io/livekit/android/LiveKit in $dex"
        break
    fi
done
[[ "$found_livekit" == 1 ]] || fail "LiveKit classes are missing from APK dex (Maven dependency not packaged?)"

# --- permissions / components (нужен aapt2 из Android SDK) ------------------
AAPT2="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}/build-tools/${ANDROID_BUILD_TOOLS:-37.0.0}/aapt2"
if [[ -x "$AAPT2" ]]; then
    PERMS="$(mktemp)"
    "$AAPT2" dump permissions "$APK" >"$PERMS"
    for perm in \
        android.permission.RECORD_AUDIO \
        android.permission.CAMERA \
        android.permission.FOREGROUND_SERVICE \
        android.permission.FOREGROUND_SERVICE_MICROPHONE \
        android.permission.FOREGROUND_SERVICE_CAMERA \
        android.permission.POST_NOTIFICATIONS; do
        grep -q "$perm" "$PERMS" || fail "missing permission in APK: $perm"
        echo "ok permission: $perm"
    done
    rm -f "$PERMS"

    MANIFEST_DUMP="$(mktemp)"
    "$AAPT2" dump xmltree --file AndroidManifest.xml "$APK" >"$MANIFEST_DUMP"
    grep -q 'LiveKitCallActivity' "$MANIFEST_DUMP" || fail "LiveKitCallActivity is not in the merged manifest"
    grep -q 'LiveKitCallService' "$MANIFEST_DUMP" || fail "LiveKitCallService is not in the merged manifest"
    # aapt2 печатает флаги сервиса числом, поэтому проверяем сам атрибут
    # (в merged manifest он обязан быть; значение microphone|camera = 0x00000020|0x00000040).
    grep -q 'foregroundServiceType' "$MANIFEST_DUMP" || fail "LiveKitCallService.foregroundServiceType missing in merged manifest"
    echo "ok manifest: LiveKitCallActivity + LiveKitCallService(foregroundServiceType)"
    rm -f "$MANIFEST_DUMP"
else
    echo "warn: aapt2 not found (ANDROID_HOME/build-tools); permission/manifest checks skipped"
fi

echo "LiveKit packaging: OK ($APK)"
