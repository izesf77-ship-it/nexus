#!/usr/bin/env bash
# No emulator required. A transient failure must never reuse the previous tree.
set -euo pipefail
source "$(dirname "$0")/../scripts/capture-ui.sh"
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
xml="$test_dir/ui.xml"
attempts=0
allow_success=yes
sleep() { :; }
adb() {
    case "$1 $2" in
        'shell uiautomator')
            attempts=$((attempts+1))
            echo "$4" >> "$test_dir/paths"
            return 0 ;;
        'pull '*)
            if ((attempts == 1)); then return 1; fi
            if ((attempts == 2)); then echo '<hierarchy>' >"$3"
            elif [[ "$allow_success" == yes ]]; then echo '<hierarchy><node text="fresh"/></hierarchy>' >"$3"
            else echo '<hierarchy/>' >"$3"
            fi ;;
        'shell rm') return 0 ;;
        *) echo "Unexpected command: $*" >&2; exit 1 ;;
    esac
}
echo '<hierarchy><node text="stale"/></hierarchy>' > "$xml"
capture_ui "$xml"
grep -q fresh "$xml"
[[ "$attempts" == 3 && $(sort -u "$test_dir/paths" | wc -l) == 3 ]]
attempts=0
allow_success=no
if capture_ui "$xml"; then exit 1; fi
[[ "$attempts" == 3 && ! -e "$xml" && ! -e "$xml.part" ]]
echo 'OK: fresh capture after pull + XML failures, no stale evidence after exhausted retries'
