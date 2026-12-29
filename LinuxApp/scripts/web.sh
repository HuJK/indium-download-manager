#!/usr/bin/env bash
# On the Linux build machine: tests the web engine (Packages/DMWebKitGTK) on a screen of its own. web.sh [CASE or testNAME]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
log="$INDIUM_HOME/logs/build-DMWebKitGTK.txt" build="$INDIUM_HOME/build/DMWebKitGTK"
place="--package-path $INDIUM_ROOT/Packages/DMWebKitGTK --scratch-path $build --force-resolved-versions $INDIUM_FLAGS"
if ! { unshare -n swift package $place resolve && swift build $place --build-tests; } > "$log" 2>&1; then
    grep -E 'error:' "$log" | grep -v '0;36m|' | sort -u | cut -c1-300 | head -40; exit 1
fi
bin="$(swift build $place --show-bin-path)"; [[ -e "$bin/libIndiumWebProcess.so" ]] || swift build $place --product IndiumWebProcess >> "$log" 2>&1
# WebKit loads all that is in the folder.
rm -rf "$build/web-process"; mkdir -p "$build/web-process"; cp "$bin/libIndiumWebProcess.so" "$build/web-process/"
[[ "${1:-}" == build ]] && exit
export INDIUM_WEB_PROCESS="$build/web-process" NO_AT_BRIDGE=1 GSETTINGS_BACKEND=memory LD_LIBRARY_PATH="$bin:$INDIUM_LIBRARIES"
# Their files are in memory, as test.sh has them: others use the disk of this machine, and a case has 50 seconds.
work="$(mktemp -d /dev/shm/indium-web.XXXXXX)"; trap 'rm -rf "$work"' EXIT
# Each case is a process of its own, with a screen of its own: side by side.
run() {
    # (Its name without spaces: WebKitGTK cannot confine its pages when the folder for a session's files has any.)
    local run="$work/${1// /-}/run" home="$work/${1// /-}/home"; mkdir -p "$work/$1" "$run" "$home"; chmod 700 "$run"
    local which="DMWebKitGTKTests.WebPortTests"; [[ "$1" != test* ]] || which="DMWebKitGTKTests.EngineTests/$1"
    (cd "$bin" && CASE="$1" HOME="$home" TMPDIR="$home" XDG_RUNTIME_DIR="$run" timeout 50 dbus-run-session -- xvfb-run -a ./DMWebKitGTKTests-test-runner "$which") > "$work/$1/log" 2>&1 && code=0 || code=$?
    echo $code > "$work/$1/code"
}
if [[ -n "${1:-}" ]]; then cases=("$1"); else mapfile -t cases < <(sed -n '/var all:/,/^    }/p' "$INDIUM_ROOT/Packages/DMKit/Sources/DMTestSupport/WebPortCases.swift" | grep -oE '\("[^"]+"' | tr -d '("'
    grep -ohE 'func test[A-Za-z]+' "$INDIUM_ROOT"/Packages/DMWebKitGTK/Tests/DMWebKitGTKTests/EngineTests.swift | cut -c6-); fi
for name in "${cases[@]}"; do run "$name" & while (( $(jobs -rp | wc -l) >= 6 )); do wait -n || true; done; done; wait
result=0
for name in "${cases[@]}"; do
    if [[ "$(cat "$work/$name/code")" == 0 ]] && grep -qE "  ok: $name|Executed 1 test, with 0 failures" "$work/$name/log"; then echo "ok      $name"; else
        echo "FAILED  $name ($(cat "$work/$name/code"))"; result=1; grep -vE 'dconf|EGL|DRI3|dbind|^Test |^$|Executed' "$work/$name/log" | cut -c1-400 | tail -14; fi
done
exit $result
