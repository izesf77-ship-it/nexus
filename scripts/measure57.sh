#!/bin/bash
set -euo pipefail
app=com.nexus.messenger.android
mkdir -p measurements
adb shell wm dismiss-keyguard
sleep 15
echo version,round,launch_ms,skip_reports,skipped_frames > measurements/results.csv
for n in 56 57 57 56; do
  dir=build$n
  (cd "$dir"; sha256sum --check SHA256SUMS.txt)
  adb uninstall "$app" >/dev/null 2>&1 || true
  adb install "$dir"/*-x86_64.apk
  sleep 3
  for i in 1 2 3; do
    adb shell am force-stop "$app"
    sleep 1
    adb logcat -c
    launch=$(adb shell am start -W -n "$app/nexus.android.MainActivity")
    echo "$launch" | grep 'Status: ok'
    ms=$(echo "$launch" | awk '/^TotalTime:/{print $2}' | tr -d '\r')
    test -n "$ms"
    sleep 6
    pid=$(adb shell pidof "$app" | tr -d '\r')
    test -n "$pid"
    logs=$(adb logcat --pid="$pid" -d)
    grep -q 'session.phase=signedOut' <<< "$logs"
    stats=$(echo "$logs" | awk '/Choreographer: Skipped [0-9]+ frames/{for(k=1;k<=NF;k++) if($k=="Skipped"){n++;s+=$(k+1)}} END{printf "%d,%d",n,s}')
    echo "$n,$i,$ms,$stats" | tee -a measurements/results.csv
  done
done
