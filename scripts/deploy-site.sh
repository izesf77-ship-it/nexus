#!/usr/bin/env bash
# Publishes site/ to the VPS and reloads Caddy.
#
#   scripts/deploy-site.sh                 # current site + APK already in site/download
#   scripts/deploy-site.sh --latest        # pull the newest APK from GitHub Actions first
#   scripts/deploy-site.sh --apk FILE.apk  # publish a specific APK
#
# version.json is derived from the APK itself, so the size and SHA-256 printed
# on the page always describe the file the user actually downloads.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SITE="$ROOT/site"
VPS="${NEXUS_VPS:-root@85.198.71.15}"
KEY="${NEXUS_VPS_KEY:-$HOME/.ssh/nexus_vps}"
REMOTE_DIR="${NEXUS_SITE_DIR:-/srv/nexus-site}"
APK=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --latest)
      tmp="$(mktemp -d)"
      gh run download --workflow=android-apk.yml --dir "$tmp" >/dev/null
      APK="$(find "$tmp" -name '*.apk' | head -1)"
      [[ -n "$APK" ]] || { echo "error: no APK in the latest artifact" >&2; exit 1; }
      shift
      ;;
    --apk)
      APK="${2:?--apk needs a path}"
      shift 2
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -n "$APK" ]]; then
  [[ -f "$APK" ]] || { echo "error: $APK not found" >&2; exit 1; }
  # Keep exactly one APK so an old build cannot linger behind the new link.
  find "$SITE/download" -name '*.apk' -delete
  cp "$APK" "$SITE/download/"
fi

APK_FILE="$(find "$SITE/download" -name '*.apk' | head -1)"
[[ -n "$APK_FILE" ]] || { echo "error: site/download has no APK" >&2; exit 1; }

python3 - "$SITE" "$APK_FILE" <<'PY'
import hashlib, json, os, re, sys

site, apk = sys.argv[1], sys.argv[2]
name = os.path.basename(apk)
# nexus-android-0.1.1-build-2.apk -> version 0.1.1, build 2
m = re.search(r"-(\d+\.\d+\.\d+)-build-(\d+)\.apk$", name)
version, build = (m.group(1), m.group(2)) if m else ("0.0.0", "0")
size = os.path.getsize(apk)
digest = hashlib.sha256()
with open(apk, "rb") as fh:
    for chunk in iter(lambda: fh.read(1 << 20), b""):
        digest.update(chunk)

meta = {
    "version": version,
    "build": build,
    "file": name,
    "size_bytes": size,
    "size_human": f"{size / 1024 / 1024:.0f} МБ",
    "sha256": digest.hexdigest(),
    "abi": "arm64-v8a",
    "min_sdk": 26,
}
with open(os.path.join(site, "download", "version.json"), "w", encoding="utf-8") as fh:
    json.dump(meta, fh, ensure_ascii=False, indent=2)
print(f"{meta['file']}  {meta['size_human']}  {meta['sha256'][:16]}…")
PY

echo "==> uploading to $VPS:$REMOTE_DIR"
tar -C "$SITE" -cf - . | ssh -i "$KEY" -o StrictHostKeyChecking=no "$VPS" \
  "mkdir -p '$REMOTE_DIR' && tar -C '$REMOTE_DIR' -xf - && \
   find '$REMOTE_DIR/download' -name '*.apk' ! -name '$(basename "$APK_FILE")' -delete"

echo "==> reloading caddy"
ssh -i "$KEY" -o StrictHostKeyChecking=no "$VPS" \
  "docker exec nexus-caddy-1 caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1 | tail -2"

echo "==> https://nexus.valhalla.zoomix-one.ru/"
