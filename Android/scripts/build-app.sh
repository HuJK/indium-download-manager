#!/usr/bin/env bash
# Builds the Android app on the Linux build machine: libIndium.so for the CPU, then the package.
# Usage: build-app.sh [arm64] [debug|release]
set -euo pipefail
here="$(dirname "${BASH_SOURCE[0]}")"
. "$here/env-linux.sh"
"$here/build-library.sh" "${1:-arm64}" "${2:-debug}"
mode="${2:-debug}"
export GRADLE_OPTS="${GRADLE_OPTS:-} -Dorg.gradle.daemon.idletimeout=600000"
gradle -p "$INDIUM_ROOT/Android" --project-cache-dir "$INDIUM_HOME/build/gradle" --console=plain -q "assemble${mode^}"
ls -l "$INDIUM_ROOT/Android/app/build/outputs/apk/$mode/"*.apk | awk '{print $5, $9}'
