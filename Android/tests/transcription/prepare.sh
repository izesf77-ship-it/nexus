#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p src/main/assets
cp ../../app/src/main/kotlin/{LocalTranscript,TranscriptAudio,TranscriptModels}.kt src/main/java/nexus/android/
cd src/main/assets
for pair in ru:0.22 en-us:0.15; do
    lang=${pair%:*}
    id=${lang%%-*}
    if [[ ! -s "$id.zip" ]]; then
        curl --fail --max-time 450 --retry 2 -o "$id.zip" "https://alphacephei.com/vosk/models/vosk-model-small-${lang}-${pair#*:}.zip"
    fi
    if [[ "$id" == ru ]]; then
        phrase='Один, два, три, четыре, пять, шесть, семь, восемь, девять, десять.'
    else
        phrase='One, two, three, four, five, six, seven, eight, nine, ten.'
    fi
    espeak-ng -v "$lang" -s 125 -w "$id.wav" "$phrase"
    ffmpeg -loglevel error -y -i "$id.wav" -ar 44100 -ac 1 -c:a aac "$id.m4a"
    ffmpeg -loglevel error -y -f lavfi -i color=c=blue:s=240x240:r=12 -i "$id.wav" -ar 48000 -ac 2 -c:v libx264 -c:a aac -shortest "$id.mp4"
    rm "$id.wav"
done
ffmpeg -loglevel error -y -f lavfi -i color=c=black:s=240x240:r=12 -t 1 -c:v libx264 -an silent.mp4
sha256sum --check <<'HASH'
961d5ff98a17f4aa6de69864d0aa71fa5bac682301d2b5d17a3f24c5c99a46d4  ru.zip
30f26242c4eb449f948e42cb302dd7a686cb29a3423a8367f99ff41780942498  en.zip
HASH
