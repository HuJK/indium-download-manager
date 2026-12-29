#!/usr/bin/env bash
# Runs the shared cases for web engines (DMTestSupport, WebPortCases) in the app, in the emulator on this Mac: a web view needs
# an app around it. The app has to be a debug build made with INDIUM_TESTS=1 (build-app.sh), and installed.
# Usage: test-web.sh [case]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
SERIAL="${ANDROID_SERIAL:-emulator-5580}" APP=org.hujk.indium
device() { adb -s "$SERIAL" "$@"; }
device shell am force-stop "$APP"
device logcat -c
device shell am start -W -n "$APP/.MainActivity" --es testWeb "'${1:-}'" > /dev/null
# (What the one before said last may come only now.)
pid="$(device shell pidof "$APP" | tr -d '\r')"
said() {
    device logcat -d -v brief -s Indium:V AndroidRuntime:E libc:F DEBUG:F | grep -v '^-* beginning of' | awk -v pid="$pid" '!/^.\/Indium / || $0 ~ "\\( *" pid "\\)"'
}
for _ in $(seq 400); do
    sleep 1
    ! said | grep 'web case: end' > /dev/null || break
    [[ "$(device shell pidof "$APP" | tr -d '\r')" == "$pid" ]] || { echo "the app ended"; break; }
done
said | tee "$INDIUM_SCRATCH/logs/android-web.txt"
grep -q 'web case: end' "$INDIUM_SCRATCH/logs/android-web.txt"
! grep -q 'web case: FAILED' "$INDIUM_SCRATCH/logs/android-web.txt"
