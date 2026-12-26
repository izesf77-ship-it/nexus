#!/usr/bin/env bash
# Offline checks only. Optional argument: signed universal APK for asset comparison.
set -euo pipefail
if (( $# > 1 )); then echo "usage: $0 [apk]" >&2; exit 2; fi
apk=${1:-}
if [[ -n "$apk" && "$apk" != /* ]]; then apk="$PWD/$apk"; fi
cd "$(dirname "$0")/../.."
export SWIFT_FRONTEND="${SWIFT_FRONTEND:-swift-frontend}"
"$SWIFT_FRONTEND" -parse Sources/NexusAndroid/*.swift
# Skip's Android bridge generates references in a separate source file.
if grep -nE '^(private|fileprivate) struct [[:alnum:]_]+(<[^>]+>)?: View[[:space:]]*\{' Sources/NexusAndroid/*.swift; then
    echo "Skip cannot bridge private Android views" >&2
    exit 1
fi
bash -n Android/scripts/emulator-smoke.sh
for script in scripts/android/check-*.sh; do
    echo "$script"
    bash "$script"
done
for script in scripts/android/check-*.py; do
    echo "$script"
    if [[ "$script" == */check-icons.py && -n "$apk" ]]; then
        python3 "$script" "$apk"
    else
        python3 "$script"
    fi
done
node scripts/android/verify-lifecycle.mjs
