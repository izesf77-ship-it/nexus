#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
adb install -r build/outputs/apk/debug/*-debug.apk
adb logcat -c
adb shell am start -W -n com.nexus.qa.offlinespeech/nexus.android.SpeechCheck
for i in {1..120}; do
    adb logcat -d -s NxSpeechTest AndroidRuntime > speech.log
    if grep -Fq 'PASS offline audio and round video' speech.log; then cat speech.log;exit 0;fi
    if grep -Eq 'FAIL offline speech check|FATAL EXCEPTION' speech.log; then break;fi
    sleep 2
done
cat speech.log
exit 1
