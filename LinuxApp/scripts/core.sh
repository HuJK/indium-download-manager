#!/usr/bin/env bash
# On the Linux build machine: builds the app's Swift half (Desktop/Core). The program is $INDIUM_HOME/build/Desktop/program.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
log="$INDIUM_HOME/logs/build-Desktop.txt"
place="--package-path $INDIUM_ROOT/Desktop/Core --scratch-path $INDIUM_HOME/build/Desktop --force-resolved-versions $INDIUM_FLAGS"
# What Java calls and is called with.
java="${JAVA_HOME:-$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")}/include"
headers="-Xcc -I$java -Xcc -I$java/linux"
if ! { unshare -n swift package $place resolve && swift build $place $headers; } > "$log" 2>&1; then
    grep -E 'error:' "$log" | grep -v '0;36m|' | sort -u | cut -c1-300 | head -40; exit 1
fi
# What WebKit loads into its web processes; it takes all that is in the folder.
mkdir -p "$INDIUM_HOME/build/Desktop/web-process"
cc -std=gnu17 -O2 -fPIC -shared -o "$INDIUM_HOME/build/Desktop/web-process/libIndiumWebProcess.so" "$INDIUM_ROOT/Packages/DMWebKitGTK/Sources/IndiumWebProcess/process.c" $(pkg-config --cflags --libs webkit2gtk-web-extension-4.1)
ln -sfn "$(swift build $place --show-bin-path)" "$INDIUM_HOME/build/Desktop/program"
echo "built $(ls -la "$INDIUM_HOME/build/Desktop/program/Indium" | awk '{print $5}') bytes"; grep -E 'warning:' "$log" | grep Desktop/Core | sort -u | cut -c1-200 | head || true
