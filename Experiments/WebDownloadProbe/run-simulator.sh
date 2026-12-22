#!/bin/sh
# usage: run-simulator.sh <simulator udid> [report name]
#
# Builds SimApp, runs it once on the simulator, prints its report and copies it to
# results/<report name>.json.
set -e
cd "$(dirname "$0")"
udid=$1
name=${2:-ios-simulator}
# An absolute path, outside this folder.
derived=${PROBE_DERIVED_DATA:-${TMPDIR:-/tmp}/WebDownloadProbe-derived}
(cd SimApp && xcodegen generate >/dev/null && xcodebuild -project WebDownloadProbeApp.xcodeproj \
    -scheme WebDownloadProbeApp -configuration Debug -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$derived" build | grep -E "error:|BUILD")
xcrun simctl terminate "$udid" com.example.webdownloadprobe 2>/dev/null || true
xcrun simctl install "$udid" "$derived/Build/Products/Debug-iphonesimulator/WebDownloadProbeApp.app"
documents=$(xcrun simctl get_app_container "$udid" com.example.webdownloadprobe data)/Documents
mkdir -p "$documents" results
: > "$documents/pending"
rm -f "$documents/report.json"
xcrun simctl launch "$udid" com.example.webdownloadprobe >/dev/null
tries=0
# The app removes `pending` when it has written its report.
while [ -f "$documents/pending" ] && [ $tries -lt 40 ]; do sleep 3; tries=$((tries + 1)); done
xcrun simctl terminate "$udid" com.example.webdownloadprobe 2>/dev/null || true
cat "$documents/report.json"
echo
cp "$documents/report.json" "results/$name.json"
