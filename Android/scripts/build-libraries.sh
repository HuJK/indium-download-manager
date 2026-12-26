#!/usr/bin/env bash
# Builds every library in another language that the app has, on the Linux build machine, one after the other. What is up to date stays.
# Usage: build-libraries.sh
set -euo pipefail
here="$(dirname "${BASH_SOURCE[0]}")"
for library in curl ffmpeg libtorrent runtime wasm ed2k; do
    echo "== $library"
    nice bash "$here/build-$library.sh"
done
