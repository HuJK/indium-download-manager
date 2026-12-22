#!/bin/sh
# usage: run-simulator.sh <simulator udid> [words in the names of the cases to run] [report name]
#        PROBE_MODE=divert run-simulator.sh <simulator udid> "" divert-ios-simulator
#
# Builds SimApp, runs it once on the simulator and prints its report. The report is also copied
# to results/<report name>.json.
set -e
cd "$(dirname "$0")"
udid=$1
only=${2:-}
name=${3:-ios-simulator}
# An absolute path, outside the package.
derived=${PROBE_DERIVED_DATA:-${TMPDIR:-/tmp}/WebProxyProbe-derived}
(cd SimApp && xcodegen generate >/dev/null && xcodebuild -project ProxyProbeApp.xcodeproj -scheme ProxyProbeApp \
    -configuration Debug -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" build \
    | grep -E "error:|BUILD")
xcrun simctl terminate "$udid" com.example.proxyprobe 2>/dev/null || true
xcrun simctl install "$udid" "$derived/Build/Products/Debug-iphonesimulator/ProxyProbeApp.app"
documents=$(xcrun simctl get_app_container "$udid" com.example.proxyprobe data)/Documents
mkdir -p "$documents" results
: > "$documents/pending"
rm -f "$documents/report.txt" "$documents/report.json"
SIMCTL_CHILD_PROBE_ONLY="$only" SIMCTL_CHILD_PROBE_MODE="${PROBE_MODE:-}" xcrun simctl launch "$udid" com.example.proxyprobe >/dev/null
tries=0
# The app removes `pending` when it has written its report.
while [ -f "$documents/pending" ] && [ $tries -lt 100 ]; do sleep 3; tries=$((tries + 1)); done
cat "$documents/report.txt"
echo
cp "$documents/report.json" "results/$name.json"
