#!/usr/bin/env bash
# On the Linux build machine: runs the app without a window (LinuxApp/probe) against a server of its own: a download through the
# new-task window, one that is cut off by quitting and goes on at the next start, and what it asks of the desktop.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
java="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")"
work="$(mktemp -d)"; server=; trap '[[ -z "$server" ]] || kill "$server" 2>/dev/null; rm -rf "$work"' EXIT
mkdir -p "$work/classes" "$work/lib" "$work/files/Languages/en"
javac -d "$work/classes" "$INDIUM_ROOT"/LinuxApp/probe/org/hujk/indium/*.java
(cd "$work/classes" && "$java/bin/jar" cf "$work/lib/probe.jar" .)
cp -r "$INDIUM_ROOT/App/BuiltinPlugins" "$INDIUM_ROOT/App/PreinstalledPlugins" "$work/files/"
python3 -I "$INDIUM_ROOT/LinuxApp/test/serve.py" > "$work/served.txt" & server=$!
until grep -q port "$work/served.txt" 2>/dev/null; do sleep 0.1; done
url="http://127.0.0.1:$(awk '/^port/ {print $2}' "$work/served.txt")/big.bin"
app() { # steps
    INDIUM_WEB_PROCESS="$INDIUM_HOME/build/Desktop/web-process" PROBE="$1" INDIUM_MAIN=org/hujk/indium/Probe INDIUM_JAVA="$java" INDIUM_SCREENS="$work/lib" INDIUM_FILES="$work/files" INDIUM_HOME="$work/home" \
        XDG_DATA_HOME="$work/data" LD_LIBRARY_PATH="$INDIUM_LIBRARIES" timeout 60 dbus-run-session -- "$RUN" 2> >(grep -vE 'dconf|Gtk-WARNING' | cut -c1-300 >&2) || echo "exit $?"
}
RUN="$INDIUM_HOME/build/Desktop/program/Indium"
echo "-- begins, and is quit in the middle"
app "wait home \"filters\"
send newTaskWith {\"links\":\"$url\"}
wait places \"pages\":\[\"([^\"]+)
wait \$1 big.bin
send act {\"page\":\"\$1\",\"act\":\"bar/Download\"}
wait home \"id\":\"([0-9A-F-]{36})\"
wait home \"state\":\"downloading\"
wait home \"rate\":\"([^\"]+/s)
sleep 1500
say home \"fraction\":([0-9.]+)
send quit
sleep 1500"
echo "-- goes on at the next start"
app "wait home \"state\":\"completed\"
say home \"path\":\"([^\"]+)
send quit
sleep 1500"
cat "$work/served.txt" | tail -n +2
curl -s "$url" | cmp - "$work/home/Downloads/big.bin" && echo "the file is the same"
