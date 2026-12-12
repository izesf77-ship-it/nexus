#!/usr/bin/env bash
#
# Verifies that the built iOS app really has the pinned LiveKit Swift SDK
# compiled in and its dynamic WebRTC framework embedded, and that SwiftPM
# resolved the exact pin from ios/project.yml.
#
# Why this exists: the LiveKit adapter (ios/Nexus/Features/Calls/LiveKitClient.swift)
# is compiled under `#if canImport(LiveKit)`. If XcodeGen or SwiftPM silently
# drops the package, the build still succeeds — with the honest
# NXUnavailableLiveKitClient stub — and every call then fails at runtime with
# "LiveKit SDK не подключён". This script turns that silent downgrade into a
# hard CI failure before the IPA is published.
#
# Usage:
#   bash ios/scripts/verify-livekit-frameworks.sh --ipa <file.ipa>
#   bash ios/scripts/verify-livekit-frameworks.sh --app <path/to/Nexus.app>
#   [--ios-dir <dir>] [--expected-version <version>]
#
# Exit 0 means all of:
#   1. ios/project.yml pins client-sdk-swift to the exact version;
#   2. the generated Xcode project carries the same exact pin;
#   3. Package.resolved pins livekit/client-sdk-swift to that version (and the
#      SDK's own exact WebRTC/FFI packages);
#   4. the app binary really contains the canImport(LiveKit) adapter (not the
#      fallback stub) and links LiveKitWebRTC.framework;
#   5. LiveKitWebRTC.framework is embedded under Nexus.app/Frameworks with an
#      arm64 slice (unsigned IPA: no code signature required).
#
# Expected version: 2.21.0 — last stable release (2026-12-07), verified against
# its tag sources; the SDK's own CI builds it on Xcode 27 (runs-on: xcode-27)
# and its Package.swift declares iOS 13+, so the app's iOS 17 target is fine.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
EXPECTED_VERSION="2.21.0"
EXPECTED_WEBRTC="150.7871.10"
EXPECTED_FFI="0.13.4"

APP=""
IPA=""

die() {
  printf '::error::verify-livekit: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'verify-livekit: %s\n' "$*"
}

warn() {
  printf '::warning::verify-livekit: %s\n' "$*"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --ipa)              IPA="${2:-}"; shift 2 ;;
    --app)              APP="${2:-}"; shift 2 ;;
    --ios-dir)          IOS_DIR="${2:-}"; shift 2 ;;
    --expected-version) EXPECTED_VERSION="${2:-}"; shift 2 ;;
    -h|--help)          sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)                  die "unknown argument: $1" ;;
  esac
done

[ -n "$APP" ] || [ -n "$IPA" ] || die "one of --ipa or --app is required"
[ -d "$IOS_DIR" ] || die "iOS directory not found: $IOS_DIR"

# --- 1. the source of truth pins the SDK exactly ---------------------------
PROJECT_SPEC="$IOS_DIR/project.yml"
[ -f "$PROJECT_SPEC" ] || die "project spec not found: $PROJECT_SPEC"
grep -q 'url: https://github.com/livekit/client-sdk-swift' "$PROJECT_SPEC" \
  || die "$PROJECT_SPEC does not reference the official LiveKit Swift SDK"
grep -q "exactVersion: $EXPECTED_VERSION" "$PROJECT_SPEC" \
  || die "$PROJECT_SPEC does not pin LiveKit to exactVersion $EXPECTED_VERSION (no floating ranges allowed)"
note "project.yml pin: client-sdk-swift exactVersion $EXPECTED_VERSION"

# --- 2. the generated project carries the same exact pin -------------------
PROJECT="$IOS_DIR/Nexus.xcodeproj/project.pbxproj"
[ -f "$PROJECT" ] || die "generated project not found: $PROJECT (run xcodegen generate first)"
grep -q 'https://github.com/livekit/client-sdk-swift' "$PROJECT" \
  || die "generated project has no LiveKit package reference; ios/project.yml was not applied by XcodeGen"
# The .pbxproj is an OpenStep plist: locate the package reference block and
# require an exactVersion requirement inside it (no upToNextMajor/floating).
python3 - "$PROJECT" "$EXPECTED_VERSION" <<'PY'
import sys

path, expected = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()
if "client-sdk-swift" not in text:
    sys.exit("::error::verify-livekit: generated project has no client-sdk-swift reference")
if "XCRemoteSwiftPackageReference" not in text:
    sys.exit("::error::verify-livekit: client-sdk-swift is not a remote Swift package reference")
# The exact requirement block may be far from the product dependency that
# mentions client-sdk-swift, so this is a whole-file invariant: XcodeGen emits
# kind/version on separate lines with this exact spelling.
if "kind = exactVersion;" not in text:
    sys.exit("::error::verify-livekit: LiveKit package requirement is not exactVersion (floating range)")
if f"version = {expected};" not in text:
    sys.exit(f"::error::verify-livekit: LiveKit package is not pinned to {expected}")
print(f"verify-livekit: generated project pin: LiveKit exactVersion {expected}")
PY

# --- 3. SwiftPM resolved graph matches the pin -----------------------------
RESOLVED=""
CANDIDATE="$IOS_DIR/Nexus.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
if [ -f "$CANDIDATE" ]; then
  RESOLVED="$CANDIDATE"
fi
if [ -z "$RESOLVED" ]; then
  RESOLVED="$(find "$IOS_DIR" -maxdepth 6 -path '*/swiftpm/Package.resolved' -type f 2>/dev/null | head -1)"
fi
[ -n "$RESOLVED" ] || die "Package.resolved not found: xcodebuild never resolved the Swift packages (LiveKit would compile as stub)"
python3 - "$RESOLVED" "$EXPECTED_VERSION" "$EXPECTED_WEBRTC" "$EXPECTED_FFI" <<'PY'
import json
import sys

path, expected, expected_webrtc, expected_ffi = sys.argv[1:5]
with open(path, "r", encoding="utf-8") as handle:
    data = json.load(handle)
pins = data.get("pins", data.get("object", {}).get("pins", []))
by_url = {}
for pin in pins:
    url = pin.get("location") or pin.get("repositoryURL") or ""
    state = pin.get("state") or {}
    by_url[url] = state.get("version")

def require(slug, want):
    matches = [version for url, version in by_url.items() if slug in url]
    if not matches:
        sys.exit(f"::error::verify-livekit: resolved graph has no {slug} pin")
    if want not in matches:
        sys.exit(f"::error::verify-livekit: {slug} resolved to {matches}, expected exactly {want}")
    print(f"verify-livekit: resolved {slug} = {want}")

require("livekit/client-sdk-swift", expected)
# The SDK itself pins WebRTC and its Rust FFI exactly; verify the pinned SDK
# brought exactly those, so a silently substituted binary fails CI.
require("livekit/webrtc-xcframework", expected_webrtc)
require("livekit/livekit-ffi-xcframework", expected_ffi)
PY
note "Package.resolved matches the exact pin"

# --- 4. locate the app bundle ---------------------------------------------
WORK=""
cleanup() {
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT

if [ -z "$APP" ]; then
  [ -f "$IPA" ] || die "IPA not found: $IPA"
  WORK="$(mktemp -d)"
  unzip -q "$IPA" -d "$WORK" || die "cannot unzip $IPA"
  APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' 2>/dev/null | head -1)"
  [ -n "$APP" ] || die "IPA has no Payload/*.app"
fi
[ -d "$APP" ] || die "app bundle not found: $APP"
APP_PLIST="$APP/Info.plist"
[ -f "$APP_PLIST" ] || die "app bundle has no Info.plist"

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_PLIST" 2>/dev/null || true)"
[ -n "$EXEC_NAME" ] || EXEC_NAME="Nexus"
EXEC="$APP/$EXEC_NAME"
[ -f "$EXEC" ] || die "app executable is missing: $EXEC"

# --- 5. canImport(LiveKit) path really compiled ----------------------------
# The real adapter only exists when the package is linked; the fallback stub
# build contains no NXLiveKitNativeClient type at all. Swift type metadata
# keeps the mangled type name in the binary, so this is a direct check of the
# canImport branch — not a guess.
grep -a -q 'NXLiveKitNativeClient' "$EXEC" \
  || die "app binary has no NXLiveKitNativeClient: canImport(LiveKit) was false at compile time (stub build), calls would fail without media"
note "app binary contains NXLiveKitNativeClient (real LiveKit adapter compiled)"

if command -v otool >/dev/null 2>&1; then
  otool -L "$EXEC" | grep -q 'LiveKitWebRTC.framework/LiveKitWebRTC' \
    || die "app executable does not link LiveKitWebRTC.framework; LiveKit media would crash at first use"
  note "executable links LiveKitWebRTC.framework"
fi

# --- 6. dynamic WebRTC framework embedded under Frameworks/ ---------------
FRAMEWORKS="$APP/Frameworks"
[ -d "$FRAMEWORKS" ] || die "app bundle has no Frameworks/ directory; LiveKitWebRTC is not embedded"
WEBRTC="$FRAMEWORKS/LiveKitWebRTC.framework"
[ -d "$WEBRTC" ] || die "Frameworks/ has no LiveKitWebRTC.framework (LiveKit links it dynamically)"
WEBRTC_BIN="$WEBRTC/LiveKitWebRTC"
[ -f "$WEBRTC_BIN" ] || die "LiveKitWebRTC.framework has no LiveKitWebRTC binary"
if command -v lipo >/dev/null 2>&1; then
  ARCHS="$(lipo -archs "$WEBRTC_BIN" 2>/dev/null || true)"
  printf '%s' "$ARCHS" | grep -q 'arm64' \
    || die "LiveKitWebRTC.framework has no arm64 slice: $ARCHS"
  note "LiveKitWebRTC.framework archs = $ARCHS"
else
  note "LiveKitWebRTC.framework present (lipo unavailable)"
fi

# RustLiveKitFFI comes from livekit/livekit-ffi-xcframework. Depending on how
# cargo-swift packages it, it is either an embedded dynamic framework or a
# static slice linked into the app; a successful link of the LiveKit Swift
# module already proves the FFI layer resolved, so this is informational.
if [ -d "$FRAMEWORKS/RustLiveKitFFI.framework" ]; then
  note "RustLiveKitFFI.framework embedded"
elif printf '%s' "$(otool -L "$EXEC" 2>/dev/null || true)" | grep -q 'RustLiveKitFFI.framework'; then
  note "executable links embedded RustLiveKitFFI.framework"
else
  note "no separate RustLiveKitFFI.framework: FFI is linked into the app binary (cargo-swift static slice expected)"
fi

# --- 7. sanity: bundle identity ------------------------------------------
if [ -x /usr/libexec/PlistBuddy ]; then
  BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PLIST" 2>/dev/null || true)"
  [ -n "$BUNDLE_ID" ] || die "app Info.plist has no CFBundleIdentifier"
  note "bundle id = $BUNDLE_ID"
else
  # verify-ipa.sh owns the identity checks; this is only a sanity note.
  note "bundle id: skipped (PlistBuddy unavailable)"
fi

note "OK: LiveKit $EXPECTED_VERSION is compiled in, WebRTC framework is embedded, and the pin is exact"
