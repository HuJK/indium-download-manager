#!/usr/bin/env bash
# Runs the cases for folders the user picked (FileTests.swift) in the app, in the emulator on this Mac. The app has to be a debug
# build made with INDIUM_TESTS=1 (build-app.sh), installed, and the folder Films picked in it once (Save In, Other Places).
# Usage: test-files.sh [card]      card: the folder Films on a card or a stick, which has to be picked, too. The emulator gets one with
#   adb shell sm set-virtual-disk true; adb shell sm partition "$(adb shell sm list-disks | grep disk:7)" public
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
SERIAL="${ANDROID_SERIAL:-emulator-5580}" APP=org.hujk.indium KIND="${1:-shared}"
device() { adb -s "$SERIAL" "$@"; }

# One plug-in, three times (DMKit's Tests/ProgramTests/Probe), where the app finds them.
probe="$INDIUM_ROOT/Packages/DMKit/Tests/ProgramTests/Probe" made="$INDIUM_SCRATCH/device/probe"
mkdir -p "$made"/{js,wasm,linux/opt}
plugin() {
    cat > "$made/$1/plugin.json" <<END
{ "id": "probe-$1", "name": "Probe ($1)", "version": "1", "type": "$2",
  "$3": { "env": "$1", $4, "accepts": { "schemes": ["probe"] }, "parameters": ["url", "firewall"], "permissions": { "network": ["127.0.0.1"], "storage": true, "tasks": true } } }
END
}
plugin js task engine '"entry": "probe.js"'
cp "$probe/js/probe.js" "$made/js/"
plugin wasm task engine '"entry": "probe.wasm"'
cp "$probe/wasm/probe-task.wasm" "$made/wasm/probe.wasm"
plugin linux daemon runtime '"image": "alpine:3.22.8", "overlay": "overlay.zip", "init": "/opt/probe", "port": 7317'
(cd "$probe/linux" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o "$made/linux/opt/probe" .)
(cd "$made/linux" && rm -f overlay.zip && zip -qr overlay.zip opt)
# (In the app's own folder, and its own: it could not copy what belongs to the shell.)
there=/data/local/tmp/indium-probe
device shell "rm -rf $there; mkdir -p $there"
device push "$made"/js "$made"/wasm "$made"/linux "$there/" > /dev/null
device shell "chmod -R a+rX $there; run-as $APP sh -c 'rm -rf files/probe; cp -r $there files/probe; rm -r files/probe/linux/opt'; rm -r $there"

# A file of another program's: only `content://` shows it.
films=/sdcard/Films
[[ "$KIND" != card ]] || films="$(device shell 'ls -d /storage/*-*' | tr -d '\r' | head -1)/Films"
device shell "echo theirs > $films/theirs.txt"
device shell am force-stop "$APP"
device logcat -c
device shell am start -W -n "$APP/.MainActivity" --es testFiles "$KIND" > /dev/null
for _ in $(seq 90); do
    sleep 1
    device logcat -d -s Indium:V | grep -q 'file case: end' && break
    device shell pidof "$APP" > /dev/null || { echo "the app ended"; break; }
done
device logcat -d -v brief -s Indium:V AndroidRuntime:E libc:F DEBUG:F | grep -v '^-* beginning of' | tee "$INDIUM_SCRATCH/logs/android-files-$SERIAL.txt"
grep -q 'file case: end' "$INDIUM_SCRATCH/logs/android-files-$SERIAL.txt"
! grep -qE 'file case: FAILED' "$INDIUM_SCRATCH/logs/android-files-$SERIAL.txt"
