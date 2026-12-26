#!/usr/bin/env bash
# On the Linux build machine: builds packages and runs their tests, all at the same time.
#   test.sh                           DMKit, DMCurl, DMSockets, DMMedia, TorrentKit, Ed2kKit and DMApp, every test
#   test.sh DMKit                     one package
#   test.sh DMKit DMLinuxTests/LinuxRootTests DMCoreTests/FolderAbilitiesTests     only these
# Nothing is downloaded: what a package depends on is taken from the cache of $HOME, with the network cut off.
# The tests' files are in memory, in a folder only they see: others use the disk of this machine, and some tests give a write only
# 0.3 seconds. DISK=1: on the disk.
# Logs: $INDIUM_HOME/logs/build-<package>.txt and test-<program>[-<class>].txt.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
LOGS="$INDIUM_HOME/logs"
packages=() only=()
for word in "$@"; do if [[ "$word" == */* ]]; then only+=("$word"); else packages+=("$word"); fi; done
[[ ${#packages[@]} -gt 0 ]] || packages=(DMKit DMCurl DMSockets DMMedia TorrentKit Ed2kKit DMApp)
rm -f "$LOGS"/test-*.txt
place() { echo "--package-path $INDIUM_ROOT/Packages/$1 --scratch-path $INDIUM_HOME/build/$1 --force-resolved-versions $INDIUM_FLAGS"; }

build() {
    local package="$1" tests=--build-tests log="$LOGS/build-$1.txt"
    [[ -d "$INDIUM_ROOT/Packages/$package/Tests" ]] || tests=
    if ! { unshare -n swift package $(place "$package") resolve && swift build $(place "$package") $tests; } > "$log" 2>&1; then
        echo "NOT BUILT $package"; grep -E 'error:' "$log" | sort -u | head -40; return 1
    fi
    echo "built $package"
}
if [[ " ${packages[*]} " == *" Ed2kKit "* ]]; then
    # The other user that a file is had from.
    mkdir -p "$INDIUM_HOME/build/peer"; export INDIUM_NJMULE="$INDIUM_HOME/build/peer/peer"
    cc -std=gnu17 -Wall -Wextra -o "$INDIUM_NJMULE" "$INDIUM_ROOT/LinuxApp/test/peer.c" -L"$INDIUM_HOME/media/lib" -lindiumed2k -Wl,-rpath,"$INDIUM_HOME/media/lib"
fi
building=() failed=0
for package in "${packages[@]}"; do build "$package" & building+=($!); done
for job in "${building[@]}"; do wait "$job" || failed=1; done
[[ $failed == 0 ]] || exit 1

running=() names=()
run() { # folder of the products, program, class (or classes and tests, with commas) or nothing, a short name for that
    local name="$2${3:+-${4:-$3}}" tests="${3:+$2.${3//,/,$2.}}"
    local memory='mount -t tmpfs -o size=4g indium-tests "$TMPDIR" && exec "$@"'
    [[ -z "${DISK:-}" ]] || memory='exec "$@"'
    # The harder case for the containers: the system says no other name server than one on its own loopback.
    memory='[[ ! -f /run/systemd/resolve/resolv.conf ]] || mount --bind /etc/resolv.conf /run/systemd/resolve/resolv.conf; '"$memory"
    (cd "$1" && LD_LIBRARY_PATH="$1:$INDIUM_LIBRARIES" unshare -m bash -c "$memory" tests "./$2-test-runner" ${tests:+"$tests"}) \
        > "$LOGS/test-$name.txt" 2>&1 < /dev/null &
    running+=($!) names+=("$name")
}
for package in "${packages[@]}"; do
    [[ -d "$INDIUM_ROOT/Packages/$package/Tests" ]] || continue
    products="$(swift build $(place "$package") --show-bin-path)"
    for runner in "$products"/*-test-runner; do
        program="$(basename "$runner" -test-runner)"
        if [[ ${#only[@]} -gt 0 ]]; then
            for word in "${only[@]}"; do [[ "${word%%/*}" != "$program" ]] || run "$products" "$program" "${word#*/}"; done
        elif [[ "$program" == DMLinuxTests ]]; then
            # The slowest: each class in a process of its own, with a Linux environment of its own.
            for file in "$INDIUM_ROOT/Packages/$package/Tests/$program"/*Tests.swift; do run "$products" "$program" "$(basename "$file" .swift)"; done
        elif [[ "$program" == TorrentKitTests ]]; then
            # They wait for each other's downloads most of the time: eight processes, each with some of them.
            mapfile -t all < <(cd "$products" && LD_LIBRARY_PATH="$products:$INDIUM_LIBRARIES" "./$program-test-runner" --list-tests 2> /dev/null | grep -oE '^[A-Za-z]+Tests\.[A-Za-z]+/[A-Za-z0-9]+')
            for n in 0 1 2 3 4 5 6 7; do
                part=(); for ((i = n; i < ${#all[@]}; i += 8)); do part+=("${all[$i]#"$program".}"); done
                [[ ${#part[@]} -eq 0 ]] || run "$products" "$program" "$(IFS=,; echo "${part[*]}")" "$((n + 1))"
            done
        else
            run "$products" "$program"
        fi
    done
done
for i in "${!running[@]}"; do
    result=ok
    wait "${running[$i]}" || { result=FAILED; failed=1; }
    printf '%-36s %-7s %s\n' "${names[$i]}" "$result" "$(grep -E 'Executed [0-9]+ test' "$LOGS/test-${names[$i]}.txt" | tail -1 | sed 's/^[[:space:]]*//')"
    [[ $result == ok ]] || grep -E 'error:|Fatal error' "$LOGS/test-${names[$i]}.txt" | cut -c1-400 | head -10 || true
done
exit $failed
