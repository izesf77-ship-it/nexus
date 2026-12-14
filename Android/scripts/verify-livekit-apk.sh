#!/usr/bin/env bash
#
# Проверяет, что Android-APK действительно содержит LiveKit Android SDK,
# WebRTC/FFI native-библиотеки, E2EE-классы frame cryptor и нужные разрешения,
# что arm64-сборка не разъехалась на другие ABI, и что исходный контракт
# звонка (Swift-фасад -> Kotlin bridge -> E2EE Room -> общий NXCallService)
# не потерял ключ/call_id/fail-closed поведение при следующих правках.
#
# Использование:
#   bash Android/scripts/verify-livekit-apk.sh path/to/app-release.apk
#
# Ожидаемое место вызова — шаг "Verify LiveKit media packaging" в
# .github/workflows/android-apk.yml (после того как найден APK_PATH):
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
# --- native libraries: arm64-v8a + x86_64 universal ---------------------------
# Every shipped ABI must carry the Rust MLS core, both LiveKit native
# libraries and the Swift app library. NexusCore/NexusCallCore are internal
# Swift dynamic products whose code the Skip/Swift-6.4 link embeds into
# libNexusAndroid.so (no separate module dylibs are packaged); audit-apk.py
# checks their implementation symbols and that no Swift symbol stays undefined.
EXPECTED_ABIS=(arm64-v8a x86_64)
for abi in "${EXPECTED_ABIS[@]}"; do
    for lib in \
        libnexus_crypto.so \
        liblkjingle_peerconnection_so.so \
        liblivekit_ffi.so \
        libNexusAndroid.so; do
        grep -q " lib/$abi/$lib\$" "$LIST" || fail "missing native library in APK: lib/$abi/$lib"
        echo "ok native: lib/$abi/$lib"
    done
done

# Only the two 64-bit ABIs are supported. armeabi-v7a / x86 are not built and
# must never appear as a partially populated slice.
UNSUPPORTED="$(unzip -Z1 "$APK" | awk -F/ '$1=="lib" && NF>=3 {print $2}' | sort -u | grep -Ev '^(arm64-v8a|x86_64)$' || true)"
if [[ -n "$UNSUPPORTED" ]]; then
    fail "APK contains unsupported ABI directories: $(echo "$UNSUPPORTED" | tr '\n' ' ')"
fi
echo "ok abi: arm64-v8a + x86_64 (no other ABI directories)"

# --- dex classes ------------------------------------------------------------
found_livekit=0
for dex in $(unzip -Z1 "$APK" | grep -E '^classes[0-9]*\.dex$'); do
    if unzip -p "$APK" "$dex" | grep -a -q 'io/livekit/android/LiveKit'; then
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

# --- E2EE classes: без них звонок обязан не начинаться ----------------------
# Fail closed требует не только нашего кода, но и настоящего frame cryptor в
# APK: если io.livekit:livekit-android потерял e2ee-классы, приложение не должно
# «тихо» звонить без шифрования.
found_e2ee=0
for dex in $(unzip -Z1 "$APK" | grep -E '^classes[0-9]*\.dex$'); do
    if unzip -p "$APK" "$dex" | grep -a -q 'io/livekit/android/e2ee/BaseKeyProvider'; then
        found_e2ee=1
        echo "ok dex: io/livekit/android/e2ee/BaseKeyProvider in $dex"
        break
    fi
done
[[ "$found_e2ee" == 1 ]] || fail "LiveKit E2EE classes are missing from APK dex: calls must fail closed instead of connecting without E2EE"

# --- source wiring: Swift facade -> Kotlin bridge -> E2EE Room --------------
# Эти проверки ловят рассинхрон контракта раньше устройства: имя параметра,
# потерянный call_id или «plaintext fallback» видны прямо в исходниках.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
KOTLIN_DIR="$REPO_ROOT/Android/app/src/main/kotlin"
SWIFT_DIR="$REPO_ROOT/Sources/NexusAndroid"

require_source() {
    local file="$1" pattern="$2" what="$3"
    [[ -f "$file" ]] || fail "wiring: missing file $file ($what)"
    grep -qF -- "$pattern" "$file" || fail "wiring: $what (pattern '$pattern' not found in ${file#$REPO_ROOT/})"
    echo "ok wiring: $what"
}

require_source "$SWIFT_DIR/AndroidLiveKit.swift" 'e2eeKeyBase64URL' "Swift facade passes the E2EE key to Kotlin"
require_source "$SWIFT_DIR/AndroidLiveKit.swift" 'e2eeKey: Data?' "Swift facade accepts raw-key convenience"
require_source "$SWIFT_DIR/AndroidLiveKit.swift" 'callID' "Swift facade passes the server call id"
require_source "$SWIFT_DIR/AndroidLiveKit.swift" 'isE2EEActive()' "Swift facade exposes verified E2EE state"
require_source "$SWIFT_DIR/AndroidLiveKit.swift" 'setE2EEKey(e2eeKeyBase64URL:' "Swift facade forwards MLS key rotation"
require_source "$SWIFT_DIR/AndroidLiveKitCallClient.swift" 'rotateE2EEKey' "media client forwards MLS key rotation"
require_source "$SWIFT_DIR/AndroidLiveKitCallClient.swift" 'AndroidLiveKit.launchCall(' "call client launches the real Android call Activity"
require_source "$SWIFT_DIR/AndroidLiveKitCallClient.swift" 'AndroidLiveKitCallError.e2eeKeyMissing' "media client fails closed without an E2EE key"
require_source "$SWIFT_DIR/AndroidLiveKitCallClient.swift" 'onCallEnded' "media client reflects room end back to the call flow"
require_source "$SWIFT_DIR/AndroidLiveKitCallClient.swift" 'onStateChange' "media client reflects room state back to the call flow"

require_source "$KOTLIN_DIR/LiveKitBridge.kt" 'e2eeKeyBase64URL' "Kotlin bridge accepts the E2EE key"
require_source "$KOTLIN_DIR/LiveKitBridge.kt" 'postEnded("e2ee_key_missing"' "missing E2EE key ends the call"
require_source "$KOTLIN_DIR/LiveKitBridge.kt" 'EXTRA_E2EE_KEY' "bridge forwards the key to the call Activity"
require_source "$KOTLIN_DIR/LiveKitBridge.kt" 'EXTRA_CALL_ID' "bridge forwards the call id to the call Activity"
require_source "$KOTLIN_DIR/LiveKitBridge.kt" 'postE2EE' "bridge emits E2EE state events"
require_source "$KOTLIN_DIR/LiveKitBridge.kt" 'setE2EEKey' "bridge exposes live E2EE key rotation"
require_source "$KOTLIN_DIR/LiveKitCallSession.kt" 'setE2EEKey' "session installs a rotated key into the live frame cryptor"
require_source "$KOTLIN_DIR/LiveKitBridge.kt" 'updateSnapshot' "bridge keeps a state snapshot for Swift"

require_source "$KOTLIN_DIR/LiveKitE2EE.kt" 'FrameCryptorKeyProvider' "raw call key is installed into the WebRTC key provider"
require_source "$KOTLIN_DIR/LiveKitE2EE.kt" 'KeyProviderKeySize.BITS_128' "key size matches the pinned iOS SDK default"
require_source "$KOTLIN_DIR/LiveKitE2EE.kt" 'zeroize' "call key is wiped after handoff"

require_source "$KOTLIN_DIR/LiveKitCallSession.kt" 'RoomOptions(e2eeOptions = e2eeOptions)' "Room is created with E2EE options"
require_source "$KOTLIN_DIR/LiveKitCallSession.kt" 'TrackE2EEStateEvent' "SDK E2EE state is observed"
require_source "$KOTLIN_DIR/LiveKitCallSession.kt" 'RoomEvent.Reconnecting' "reconnect state is reflected"
require_source "$KOTLIN_DIR/LiveKitCallSession.kt" 'postRemoteVideo' "remote video tracks are reflected"
require_source "$KOTLIN_DIR/LiveKitCallSession.kt" 'syncStateToBridge' "lifecycle state sync hook exists"
require_source "$KOTLIN_DIR/LiveKitCallSession.kt" 'postEnded' "terminal ended event is emitted"
require_source "$KOTLIN_DIR/LiveKitCallActivity.kt" 'EXTRA_E2EE_KEY' "call Activity validates the E2EE key (adb path too)"
require_source "$KOTLIN_DIR/LiveKitCallActivity.kt" '"e2ee_key_missing"' "call Activity fails closed without a key"
require_source "$KOTLIN_DIR/LiveKitCallActivity.kt" 'onStart' "call Activity syncs state on resume"

# Plaintext fallback is forbidden: every Room creation must be paired with
# E2EE options in the same file. (One create, at least one E2EE RoomOptions.)
CREATES="$(grep -cF 'LiveKit.create(' "$KOTLIN_DIR/LiveKitCallSession.kt" || true)"
E2EE_ROOMS="$(grep -cF 'RoomOptions(e2eeOptions' "$KOTLIN_DIR/LiveKitCallSession.kt" || true)"
[[ "$CREATES" -ge 1 ]] || fail "wiring: no LiveKit.create() call found in LiveKitCallSession.kt"
[[ "$E2EE_ROOMS" -ge "$CREATES" ]] || fail "plaintext fallback: $CREATES LiveKit.create() call(s) but only $E2EE_ROOMS E2EE RoomOptions"
if grep -qF 'LiveKit.create(ctx)' "$KOTLIN_DIR/LiveKitCallSession.kt"; then
    fail "plaintext fallback: LiveKit.create(ctx) without RoomOptions/E2EE found"
fi
echo "ok wiring: Room creation always carries E2EE options"

# The call key must never be printed/logged.
if grep -nE 'print\([^)]*e2eeKey|Log\.[a-z]+\([^)]*e2eeKey|println\([^)]*e2eeKey' \
        "$SWIFT_DIR"/*.swift "$KOTLIN_DIR"/*.kt >/dev/null 2>&1; then
    fail "E2EE key material may be logged (see matches above)"
fi
echo "ok wiring: E2EE key is not logged"

# Shared call core bridge guard: Package.swift now compiles the platform-neutral
# NXCallService (NexusCallCore) for Android, and the Android app must go through
# it instead of starting calls from the Kotlin bridge directly. If that target
# ever disappears, the old per-platform adapter path is the only thing left and
# Android/LIVEKIT.md §10 must be revisited.
if grep -q 'CallsCore/NXCallService.swift' "$REPO_ROOT/Package.swift"; then
    echo "ok wiring: Package.swift compiles the shared NXCallService for Android"
    require_source "$SWIFT_DIR/AndroidLiveKitCallClient.swift" 'NXCallMediaClient' \
        "Android media adapter implements the shared NXCallMediaClient"
    require_source "$SWIFT_DIR/AndroidCallPlatform.swift" 'NXCallPlatform(' \
        "Android builds the shared NXCallPlatform"
    require_source "$SWIFT_DIR/AndroidCallPlatform.swift" 'systemEnd(callID:' \
        "native call Activity end is routed to the shared call state machine"
    require_source "$SWIFT_DIR/NexusAndroidApp.swift" 'NXCallService.shared.attach(' \
        "Android app attaches the shared call service"
    require_source "$SWIFT_DIR/NexusAndroidApp.swift" 'NXCallKeyProviderAdapter' \
        "Android E2EE key provider is the MLS CryptoBridge adapter"
    require_source "$SWIFT_DIR/ChatView.swift" 'NXCallService.shared.startCall' \
        "Android chat UI starts calls through the shared call core"
else
    echo "warn: shared NXCallService is not listed in Package.swift — Android/LIVEKIT.md §10 wiring must be revisited"
fi

echo "LiveKit packaging: OK ($APK)"
