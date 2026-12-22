#!/bin/sh
# Builds SurfaceProbe for the simulator. PROBE_DERIVED_DATA: absolute path outside this folder.
set -e
cd "$(dirname "$0")/.."
udid=${PROBE_UDID:-7053AFFC-A379-4E2E-BAEF-8DF1D01CCF74}
derived=${PROBE_DERIVED_DATA:-${TMPDIR:-/tmp}/SurfaceProbe-derived}
xcodegen generate >/dev/null
xcodebuild -project SurfaceProbe.xcodeproj -scheme SurfaceProbe -configuration Debug \
    -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" build | grep -E "error:|BUILD"
