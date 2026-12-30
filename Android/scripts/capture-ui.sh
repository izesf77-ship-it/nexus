# Source from emulator-smoke.sh. Only retry reading the accessibility tree,
# never a tap, submission, permission prompt, or launch of the application.
capture_ui() {
    local xml="$1" attempt remote tmp="${1}.part"
    rm -f "$xml" "$tmp" || return 1
    for attempt in 1 2 3; do
        # A failed uiautomator dump can exit zero and leave an old tree on disk.
        remote="/sdcard/nexus-ui-$$-$RANDOM-$attempt.xml"
        if adb shell uiautomator dump "$remote" >/dev/null &&
           adb pull "$remote" "$tmp" >/dev/null &&
           python3 -c 'import sys, xml.etree.ElementTree as ET
try:
    root = ET.parse(sys.argv[1]).getroot()
except (ET.ParseError, OSError):
    sys.exit(1)
sys.exit(0 if root.tag == "hierarchy" and root.find("node") is not None else 1)' "$tmp"
        then
            adb shell rm -f "$remote" >/dev/null 2>&1 || true
            mv "$tmp" "$xml"
            return $?
        fi
        adb shell rm -f "$remote" >/dev/null 2>&1 || true
        rm -f "$tmp"
        echo "UI tree unavailable for $(basename "$xml") on attempt $attempt of 3" >&2
        if [[ "$attempt" != 3 ]]; then sleep 2; fi
    done
    return 1
}
