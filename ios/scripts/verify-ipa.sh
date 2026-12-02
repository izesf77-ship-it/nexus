#!/usr/bin/env bash
#
# Verifies that an unsigned IPA really is the build it claims to be, and writes
# the build manifest next to it.
#
# The checks are deliberately redundant: Info.plist says which version and
# commit the app is, the Mach-O binary contains a literal marker compiled from
# the generated BuildStamp.swift, and the UI fingerprint covers every Swift
# source file. An IPA produced from stale sources, stale DerivedData or a
# previous run cannot satisfy all three at once.
#
# Usage:
#   ios/scripts/verify-ipa.sh --ipa <file.ipa> --build-info <build-info.env> \
#                             [--manifest <file.json>]
#
# Exit code 0 means every check passed and the manifest was written.

set -euo pipefail

IPA=""
BUILD_INFO=""
MANIFEST=""

die() {
  printf '::error::verify-ipa: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'verify-ipa: %s\n' "$*"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --ipa)        IPA="${2:-}"; shift 2 ;;
    --build-info) BUILD_INFO="${2:-}"; shift 2 ;;
    --manifest)   MANIFEST="${2:-}"; shift 2 ;;
    -h|--help)    sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)            die "unknown argument: $1" ;;
  esac
done

[ -n "$IPA" ] || die "--ipa is required"
[ -f "$IPA" ] || die "IPA not found: $IPA"
[ -n "$BUILD_INFO" ] || die "--build-info is required"
[ -f "$BUILD_INFO" ] || die "build info not found: $BUILD_INFO"

# shellcheck disable=SC1090
set -a
. "$BUILD_INFO"
set +a

for required in NEXUS_VERSION NEXUS_BUILD_NUMBER NEXUS_COMMIT_SHA NEXUS_COMMIT_SHORT \
                NEXUS_BUNDLE_ID NEXUS_DISPLAY_NAME NEXUS_UI_FINGERPRINT NEXUS_CHANNEL \
                NEXUS_API_URL; do
  eval "value=\${$required:-}"
  [ -n "$value" ] || die "$BUILD_INFO does not define $required"
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

unzip -q "$IPA" -d "$WORK" || die "cannot unzip $IPA"

APP_COUNT="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' 2>/dev/null | wc -l | tr -d ' ')"
[ "$APP_COUNT" = "1" ] || die "expected exactly one .app in Payload, found $APP_COUNT"
APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
PLIST="$APP/Info.plist"
[ -f "$PLIST" ] || die "app bundle has no Info.plist"

plist_value() {
  python3 - "$PLIST" "$1" <<'PY'
import plistlib
import sys

path, key = sys.argv[1], sys.argv[2]
with open(path, "rb") as handle:
    data = plistlib.load(handle)
value = data.get(key)
if value is None:
    sys.exit(0)
print(value)
PY
}

expect_equal() {
  local key="$1" expected="$2" actual
  actual="$(plist_value "$key")"
  if [ "$actual" != "$expected" ]; then
    die "$key is '$actual', expected '$expected'"
  fi
  note "$key = $actual"
}

expect_equal CFBundleIdentifier "$NEXUS_BUNDLE_ID"
expect_equal CFBundleShortVersionString "$NEXUS_VERSION"
expect_equal CFBundleVersion "$NEXUS_BUILD_NUMBER"
expect_equal CFBundleDisplayName "$NEXUS_DISPLAY_NAME"
expect_equal NexusCommitSHA "$NEXUS_COMMIT_SHA"
expect_equal NexusBuildChannel "$NEXUS_CHANNEL"
expect_equal NexusUIFingerprint "$NEXUS_UI_FINGERPRINT"

EXEC_NAME="$(plist_value CFBundleExecutable)"
[ -n "$EXEC_NAME" ] || die "Info.plist has no CFBundleExecutable"
EXEC="$APP/$EXEC_NAME"
[ -f "$EXEC" ] || die "executable $EXEC_NAME is missing from the bundle"
[ -x "$EXEC" ] || die "executable $EXEC_NAME is not executable"
note "CFBundleExecutable = $EXEC_NAME"

MIN_OS="$(plist_value MinimumOSVersion)"
[ -n "$MIN_OS" ] || die "Info.plist has no MinimumOSVersion"
note "MinimumOSVersion = $MIN_OS"

# --- architecture ----------------------------------------------------------
if command -v lipo >/dev/null 2>&1; then
  ARCHS="$(lipo -archs "$EXEC")"
else
  ARCHS="$(file -b "$EXEC")"
fi
printf '%s' "$ARCHS" | grep -q 'arm64' || die "binary is not arm64: $ARCHS"
note "architectures = $ARCHS"

# --- provenance marker -----------------------------------------------------
EXPECTED_MARKER="nexus-build-stamp:$NEXUS_COMMIT_SHA:$NEXUS_BUILD_NUMBER:$NEXUS_UI_FINGERPRINT"
MARKERS="$(grep -a -o -E 'nexus-build-stamp:[0-9a-f]{40}:[0-9]+:[0-9a-f]{64}' "$EXEC" | sort -u || true)"
if [ -z "$MARKERS" ]; then
  die "binary has no build stamp; it was not built from the generated BuildStamp.swift"
fi
if [ "$MARKERS" != "$EXPECTED_MARKER" ]; then
  die "binary was built from different sources: found '$MARKERS', expected '$EXPECTED_MARKER'"
fi
note "build stamp = $EXPECTED_MARKER"

# --- api endpoint ----------------------------------------------------------
# A build pointed at the wrong host looks identical to a working one until the
# first request, and on a phone that surfaces as "сервер недоступен".
[ -n "${NEXUS_API_URL:-}" ] || die "$BUILD_INFO does not define NEXUS_API_URL"
grep -a -F -q "$NEXUS_API_URL" "$EXEC" \
  || die "binary does not contain the API endpoint '$NEXUS_API_URL'"
PLIST_API="$(plist_value NEXUS_API_URL)"
if [ -n "$PLIST_API" ] && [ "$PLIST_API" != "$NEXUS_API_URL" ]; then
  die "Info.plist NEXUS_API_URL is '$PLIST_API', expected '$NEXUS_API_URL'"
fi
note "api = $NEXUS_API_URL"

# --- unsigned --------------------------------------------------------------
[ ! -e "$APP/_CodeSignature" ] || die "bundle contains _CodeSignature; this is not an unsigned build"
[ ! -e "$APP/embedded.mobileprovision" ] || die "bundle contains a provisioning profile"
[ ! -e "$APP/CodeResources" ] || die "bundle contains CodeResources"
note "signature = unsigned (no _CodeSignature, no provisioning profile)"

# --- size and checksum -----------------------------------------------------
SIZE_BYTES="$(wc -c < "$IPA" | tr -d ' ')"
[ "$SIZE_BYTES" -gt 1000000 ] || die "IPA is only $SIZE_BYTES bytes; the app bundle looks empty"

if command -v shasum >/dev/null 2>&1; then
  SHA256="$(shasum -a 256 "$IPA" | awk '{print $1}')"
else
  SHA256="$(sha256sum "$IPA" | awk '{print $1}')"
fi
[ -n "$SHA256" ] || die "cannot compute the IPA checksum"
note "sha256 = $SHA256"
note "size = $SIZE_BYTES bytes"

# --- manifest --------------------------------------------------------------
if [ -n "$MANIFEST" ]; then
  NEXUS_IPA_PATH="$IPA" \
  NEXUS_IPA_SHA256="$SHA256" \
  NEXUS_IPA_SIZE="$SIZE_BYTES" \
  NEXUS_EXECUTABLE="$EXEC_NAME" \
  NEXUS_ARCHS="$ARCHS" \
  NEXUS_MIN_OS="$MIN_OS" \
  python3 - "$MANIFEST" <<'PY'
import json
import os
import sys

env = os.environ
out = {
    "schema": 1,
    "channel": env["NEXUS_CHANNEL"],
    "version": env["NEXUS_VERSION"],
    "build_number": env["NEXUS_BUILD_NUMBER"],
    "bundle_id": env["NEXUS_BUNDLE_ID"],
    "display_name": env["NEXUS_DISPLAY_NAME"],
    "commit": env["NEXUS_COMMIT_SHA"],
    "commit_short": env["NEXUS_COMMIT_SHORT"],
    "configuration": env.get("NEXUS_CONFIGURATION", ""),
    "ui_fingerprint": env["NEXUS_UI_FINGERPRINT"],
    "api_url": env.get("NEXUS_API_URL", ""),
    "signature": "unsigned",
    "built_at": env.get("NEXUS_BUILD_DATE", ""),
    "ipa": {
        "name": os.path.basename(env["NEXUS_IPA_PATH"]),
        "sha256": env["NEXUS_IPA_SHA256"],
        "size_bytes": int(env["NEXUS_IPA_SIZE"]),
    },
    "binary": {
        "executable": env["NEXUS_EXECUTABLE"],
        "architectures": env["NEXUS_ARCHS"],
        "minimum_os": env["NEXUS_MIN_OS"],
    },
    "workflow": {
        "repository": env.get("GITHUB_REPOSITORY", ""),
        "ref": env.get("GITHUB_REF", ""),
        "ref_name": env.get("GITHUB_REF_NAME", ""),
        "run_id": env.get("GITHUB_RUN_ID", ""),
        "run_number": env.get("GITHUB_RUN_NUMBER", ""),
        "run_attempt": env.get("GITHUB_RUN_ATTEMPT", ""),
        "url": (
            f"{env['GITHUB_SERVER_URL']}/{env['GITHUB_REPOSITORY']}/actions/runs/{env['GITHUB_RUN_ID']}"
            if env.get("GITHUB_SERVER_URL") and env.get("GITHUB_REPOSITORY") and env.get("GITHUB_RUN_ID")
            else ""
        ),
    },
    "toolchain": {
        "xcode": env.get("NEXUS_XCODE", ""),
        "swift": env.get("NEXUS_SWIFT", ""),
        "rust": env.get("NEXUS_RUST", ""),
        "sdk": env.get("NEXUS_SDK", ""),
    },
    "verification": {
        "bundle_id": "ok",
        "version": "ok",
        "build_number": "ok",
        "executable": "ok",
        "architecture": "ok",
        "provenance_marker": "ok",
        "api_endpoint": "ok",
        "unsigned": "ok",
        "checksum": "ok",
    },
}

path = sys.argv[1]
with open(path, "w", encoding="utf-8") as handle:
    json.dump(out, handle, indent=2, ensure_ascii=False)
    handle.write("\n")
print(f"verify-ipa: manifest written to {path}")
PY
fi

note "OK: $IPA is $NEXUS_CHANNEL $NEXUS_VERSION ($NEXUS_BUILD_NUMBER) from $NEXUS_COMMIT_SHORT"
