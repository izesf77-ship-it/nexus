#!/usr/bin/env bash
# Synthetic one-second frames and a silent AAC track. Test target only.
set -eu
cd "$(dirname "$0")/../Tests/RoundFixtures"
tmp=$(mktemp -d)
trap 'rm -f "$tmp/src.mov"; rmdir "$tmp"' EXIT
clip() {
  ffmpeg -y -loglevel error -f lavfi -i "color=$1:size=90x160:rate=30:duration=1" \
    -f lavfi -i "anullsrc=r=44100:cl=mono" -vf "drawbox=x=0:y=0:w=26:h=160:color=white:t=fill,transpose=$2" \
    -t 1 -c:v libx264 -pix_fmt yuv420p -c:a aac "$tmp/src.mov"
  ffmpeg -y -loglevel error -display_rotation:v:0 "$3" -i "$tmp/src.mov" -c copy "switch-$1.mov"
}
clip red clock 90
clip blue cclock -90
