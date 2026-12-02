#!/usr/bin/env bash
#
# Generates ios/Generated/BuildConfig.xcconfig, ios/Generated/BuildStamp.swift
# and ios/Generated/build-info.env from a single set of inputs.
#
# Everything that ends up in the IPA is derived from these three files, so the
# version, build number, commit and UI fingerprint cannot drift apart between
# the Info.plist, the Swift code and the CI manifest.
#
# Usage:
#   ios/scripts/generate-build-config.sh [options]
#
# Options:
#   --version <string>        Marketing version. Default: contents of ios/VERSION.
#   --build <integer>         Build number. Default: git commit count.
#   --channel <name>          dev | preview | production. Default: dev.
#   --configuration <name>    Debug | Release. Default: Release.
#   --commit <sha>            Commit the build is made from. Default: git HEAD.
#   --bundle-id <id>          Override the channel's bundle identifier.
#   --display-name <name>     Override the channel's home screen name.
#   --api-url <url>           Backend the build talks to. Default:
#                             https://api.nexus.chat. A dev build pointed at a
#                             local server is how registration is tested before
#                             staging exists.
#
# The channel decides the bundle identifier, because iOS treats two apps with
# the same identifier as the same app: installing a dev build over a preview
# build silently replaces it, and the home screen keeps showing the old icon.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IOS_DIR="$REPO_ROOT/ios"
OUT_DIR="$IOS_DIR/Generated"

VERSION=""
BUILD=""
CHANNEL="dev"
CONFIGURATION="Release"
COMMIT=""
BUNDLE_ID=""
DISPLAY_NAME=""
API_URL="https://api.nexus.chat"

die() {
  printf 'generate-build-config: %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '3,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version)       VERSION="${2:-}"; shift 2 ;;
    --build)         BUILD="${2:-}"; shift 2 ;;
    --channel)       CHANNEL="${2:-}"; shift 2 ;;
    --configuration) CONFIGURATION="${2:-}"; shift 2 ;;
    --commit)        COMMIT="${2:-}"; shift 2 ;;
    --bundle-id)     BUNDLE_ID="${2:-}"; shift 2 ;;
    --display-name)  DISPLAY_NAME="${2:-}"; shift 2 ;;
    --api-url)       API_URL="${2:-}"; shift 2 ;;
    -h|--help)       usage; exit 0 ;;
    *)               die "unknown argument: $1" ;;
  esac
done

case "$CHANNEL" in
  dev)
    : "${BUNDLE_ID:=com.nexus.messenger.dev}"
    : "${DISPLAY_NAME:=NEXUS Dev}"
    ;;
  preview)
    : "${BUNDLE_ID:=com.nexus.messenger.preview}"
    : "${DISPLAY_NAME:=NEXUS Preview}"
    ;;
  production)
    : "${BUNDLE_ID:=com.nexus.messenger}"
    : "${DISPLAY_NAME:=NEXUS}"
    ;;
  *)
    die "unknown channel '$CHANNEL' (expected dev, preview or production)"
    ;;
esac

case "$CONFIGURATION" in
  Debug|Release) ;;
  *) die "unknown configuration '$CONFIGURATION' (expected Debug or Release)" ;;
esac

# A build pointed at a typo'd host fails at registration time with a network
# error, which is indistinguishable from a server outage. Reject it here.
API_URL="${API_URL%/}"
python3 - "$API_URL" <<'PY' || die "api url '$API_URL' is not an http(s) URL with a host"
import sys
from urllib.parse import urlsplit

parts = urlsplit(sys.argv[1])
if parts.scheme not in ("http", "https") or not parts.hostname:
    sys.exit(1)
if any(ch in sys.argv[1] for ch in '"\\'):
    sys.exit(1)
PY

if [ -z "$VERSION" ]; then
  [ -f "$IOS_DIR/VERSION" ] || die "ios/VERSION is missing"
  VERSION="$(tr -d '[:space:]' < "$IOS_DIR/VERSION")"
fi
printf '%s' "$VERSION" | grep -Eq '^[0-9]+(\.[0-9]+)*([.-][0-9A-Za-z]+)*$' \
  || die "version '$VERSION' is not a valid marketing version"

if [ -z "$COMMIT" ]; then
  COMMIT="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null)" \
    || die "not a git checkout; pass --commit explicitly"
fi
printf '%s' "$COMMIT" | grep -Eq '^[0-9a-f]{40}$' || die "commit '$COMMIT' is not a full SHA"

if [ -z "$BUILD" ]; then
  BUILD="$(git -C "$REPO_ROOT" rev-list --count HEAD 2>/dev/null)" \
    || die "cannot derive a build number; pass --build explicitly"
fi
printf '%s' "$BUILD" | grep -Eq '^[0-9]+$' || die "build '$BUILD' must be an integer"

COMMIT_SHORT="$(printf '%s' "$COMMIT" | cut -c1-7)"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# The fingerprint covers every Swift/ObjC source plus the project definition,
# but not Generated/ itself (that would be circular). CI recomputes it from the
# checkout and requires the exact same value inside the compiled binary: a build
# made from stale sources or stale DerivedData cannot pass verification.
UI_FINGERPRINT="$(python3 - "$REPO_ROOT" <<'PY'
import hashlib
import os
import sys

root = sys.argv[1]
targets = []
for base, _dirs, names in os.walk(os.path.join(root, "ios", "Nexus")):
    for name in names:
        if name.endswith((".swift", ".h", ".m")):
            targets.append(os.path.join(base, name))
targets.append(os.path.join(root, "ios", "project.yml"))

digest = hashlib.sha256()
for path in sorted(targets):
    digest.update(os.path.relpath(path, root).encode())
    digest.update(b"\0")
    with open(path, "rb") as handle:
        digest.update(handle.read())
    digest.update(b"\0")
print(digest.hexdigest())
PY
)"
printf '%s' "$UI_FINGERPRINT" | grep -Eq '^[0-9a-f]{64}$' || die "failed to compute the UI fingerprint"

mkdir -p "$OUT_DIR"

cat > "$OUT_DIR/BuildConfig.xcconfig" <<EOF
// Generated by ios/scripts/generate-build-config.sh. Do not edit by hand.
// Values come from ios/VERSION, the git checkout and the CI run identity.

NEXUS_VERSION = $VERSION
NEXUS_BUILD_NUMBER = $BUILD
NEXUS_COMMIT_SHA = $COMMIT
NEXUS_COMMIT_SHORT = $COMMIT_SHORT
NEXUS_BUILD_DATE = $BUILD_DATE
NEXUS_CHANNEL = $CHANNEL
NEXUS_CONFIGURATION = $CONFIGURATION
NEXUS_BUNDLE_ID = $BUNDLE_ID
NEXUS_DISPLAY_NAME = $DISPLAY_NAME
NEXUS_UI_FINGERPRINT = $UI_FINGERPRINT

// NEXUS_API_URL is not here on purpose: xcconfig treats "//" as a comment, so
// every https URL would be truncated. The endpoint is compiled into
// BuildStamp.swift instead, which also makes it greppable in the binary.

MARKETING_VERSION = \$(NEXUS_VERSION)
CURRENT_PROJECT_VERSION = \$(NEXUS_BUILD_NUMBER)
PRODUCT_BUNDLE_IDENTIFIER = \$(NEXUS_BUNDLE_ID)
EOF

# build-info.env is sourced by CI and by verify-ipa.sh, so every value is
# quoted: NEXUS_DISPLAY_NAME contains a space.
env_quote() {
  printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

cat > "$OUT_DIR/build-info.env" <<EOF
NEXUS_VERSION=$(env_quote "$VERSION")
NEXUS_BUILD_NUMBER=$(env_quote "$BUILD")
NEXUS_COMMIT_SHA=$(env_quote "$COMMIT")
NEXUS_COMMIT_SHORT=$(env_quote "$COMMIT_SHORT")
NEXUS_BUILD_DATE=$(env_quote "$BUILD_DATE")
NEXUS_CHANNEL=$(env_quote "$CHANNEL")
NEXUS_CONFIGURATION=$(env_quote "$CONFIGURATION")
NEXUS_BUNDLE_ID=$(env_quote "$BUNDLE_ID")
NEXUS_DISPLAY_NAME=$(env_quote "$DISPLAY_NAME")
NEXUS_UI_FINGERPRINT=$(env_quote "$UI_FINGERPRINT")
NEXUS_API_URL=$(env_quote "$API_URL")
NEXUS_IPA_BASENAME=$(env_quote "nexus-$CHANNEL-$VERSION-build-$BUILD-$COMMIT_SHORT")
EOF

cat > "$OUT_DIR/BuildStamp.swift" <<EOF
// Generated by ios/scripts/generate-build-config.sh. Do not edit by hand.
//
// These constants are compiled into the binary. verify-ipa.sh greps the
// executable for \`marker\`: if it is absent or different, the IPA was not built
// from this checkout and the build must not be published.

import Foundation

enum BuildStamp {
    static let version = "$VERSION"
    static let build = "$BUILD"
    static let commit = "$COMMIT"
    static let commitShort = "$COMMIT_SHORT"
    static let date = "$BUILD_DATE"
    static let configuration = "$CONFIGURATION"
    static let channel = "$CHANNEL"
    static let bundleID = "$BUNDLE_ID"
    static let uiFingerprint = "$UI_FINGERPRINT"
    static let apiURL = "$API_URL"

    /// Literal marker embedded in __TEXT,__cstring. Keep it one literal string:
    /// string interpolation would only exist at runtime and would not be
    /// greppable in the Mach-O binary.
    static let marker = "nexus-build-stamp:$COMMIT:$BUILD:$UI_FINGERPRINT"

    static var report: String {
        """
        NEXUS \(version) (\(build))
        channel: \(channel)
        configuration: \(configuration)
        commit: \(commit)
        built: \(date)
        bundle: \(bundleID)
        api: \(apiURL)
        ui: \(uiFingerprint)
        \(marker)
        """
    }
}
EOF

printf 'version=%s build=%s channel=%s bundle=%s commit=%s\n' \
  "$VERSION" "$BUILD" "$CHANNEL" "$BUNDLE_ID" "$COMMIT_SHORT"
printf 'wrote %s\n' "$OUT_DIR/BuildConfig.xcconfig"
printf 'wrote %s\n' "$OUT_DIR/BuildStamp.swift"
printf 'wrote %s\n' "$OUT_DIR/build-info.env"
