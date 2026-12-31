#!/usr/bin/env bash
# Builds the app of a release on the Linux build machine from nothing, every library too, in a new folder: nothing that an
# earlier build left gets into it. The tools and the sources (fetch-sources.sh) are those of INDIUM_HOME.
# Another build of the same sources, in whatever folder, gives the same package (compare.sh).
# Usage: build-release.sh FOLDER
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
[[ $# == 1 && ! -e "$1" ]] || { echo "error: a folder that is not there yet is needed" >&2; exit 1; }
mkdir -p "$1/src"
folder="$(cd "$1" && pwd)"
bash "$INDIUM_ROOT/Android/scripts/fetch-sources.sh"
for part in android-sdk gradle swift swift-sdks rust cargo downloads ish-arm64; do
    [[ -d "$INDIUM_HOME/$part" ]] || { echo "error: $INDIUM_HOME/$part is not there" >&2; exit 1; }
    ln -s "$(readlink -f "$INDIUM_HOME/$part")" "$folder/$part"
done
tar -C "$INDIUM_ROOT" --exclude=./.git --exclude=./Android/app/build --exclude=./Linux/subprojects/ish -cf - . | tar -C "$folder/src" -xf -
export INDIUM_HOME="$folder"
bash "$folder/src/Android/scripts/build-libraries.sh"
bash "$folder/src/Android/scripts/build-app.sh" arm64 release
places="$(for library in "$folder"/build/app/jniLibs/*/*.so; do strings -a "$library"; done | grep -F -m 9 "$folder" || true)"
[[ -z "$places" ]] || { echo "error: this folder's name is in it:"$'\n'"$places" >&2; exit 1; }
