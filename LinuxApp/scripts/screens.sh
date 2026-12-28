#!/usr/bin/env bash
# On the Linux build machine: builds the screens (Desktop/App) without its Gradle file, which would fetch another Kotlin.
#   screens.sh libraries   fetches their libraries (LinuxApp/screens): once
#   screens.sh             compiles them and gathers the app's files, into $INDIUM_HOME/build/screens/{lib,native,files}
#   screens.sh pictures    pictures of them all, in build/screens/pictures
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
export JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")" GRADLE_USER_HOME="$INDIUM_HOME/home/.gradle"
app="$INDIUM_ROOT/Desktop/App" libraries="$INDIUM_HOME/screens/lib" kotlin="$INDIUM_HOME/kotlin" out="$INDIUM_HOME/build/screens" log="$INDIUM_HOME/logs/screens.txt"
if [[ "${1:-}" == libraries ]]; then
    cd "$INDIUM_ROOT/LinuxApp/screens"
    "${GRADLE:-/root/indium/gradle/bin/gradle}" --no-daemon --console=plain --project-cache-dir "$INDIUM_HOME/build/screens-gradle" names libraries "-Pcpu=$INDIUM_CPU" "-Pout=$libraries" > "$log" 2>&1 || { tail -20 "$log"; exit 1; }
    ! grep MISSING "$log"; ls "$libraries" | wc -l; exit
fi
mkdir -p "$out"
compile() { # OUT CLASSPATH SOURCES...
    local to="$1" with="$2"; shift 2
    java -Xmx2g -cp "$kotlin/*:$(echo "$libraries"/org.jetbrains.annotations-*.jar)" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect -jvm-target 21 -classpath "$with" -d "$to" \
        -Xplugin="$(echo "$kotlin"/kotlin-compose-compiler-plugin-embeddable-*.jar)" -Xplugin="$(echo "$kotlin"/kotlin-serialization-compiler-plugin-embeddable-*.jar)" "$@" > "$log" 2>&1 \
        || { grep -E "error:|Caused by" -A2 "$log" | cut -c1-300 | head -60; exit 1; }
}
all="$(echo "$libraries"/*.jar | tr ' ' ':')"
if [[ "${1:-}" == pictures ]]; then
    compile "$out/pictures.jar" "$all:$out/lib/indium-screens.jar" "$app/src/test/kotlin"
    java -Djava.awt.headless=true "-Djava.library.path=$out/native" "-Dskiko.library.path=$out/native" -cp "$out/pictures.jar:$out/lib/*" org.hujk.indium.PicturesKt "$out/pictures" ${2:+"$2"} 2>&1 | tail -30; ls "$out/pictures"; exit
fi
rm -rf "$out/lib" "$out/native" "$out/classes"; mkdir -p "$out/lib"
compile "$out/classes" "$all" "$app/src/main/kotlin"
[[ ! -d "$app/src/main/resources" ]] || cp -r "$app/src/main/resources/." "$out/classes/"
"$JAVA_HOME/bin/jar" cf "$out/lib/indium-screens.jar" -C "$out/classes" .
python3 -I "$INDIUM_ROOT/LinuxApp/scripts/natives.py" "$libraries" "$out" "$INDIUM_CPU"
python3 -I "$INDIUM_ROOT/LinuxApp/scripts/files.py" "$INDIUM_ROOT" "$out/files"
echo "built the screens: $(ls "$out/lib" | wc -l) libraries, $(ls "$out/files/Languages" | wc -l) languages"
