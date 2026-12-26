#!/bin/sh
# Builds the programs that the tests of DMKit and DMMedia run in containers (Go, for linux-arm64) and copies them to C:\indium\guests on the Windows
# build machine, which has no Go. The tests find them there (Tests/DMLinuxTests/Guests.swift).
set -eu
top=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
. "$scratch/machines"
out="$scratch/guests"
export GOCACHE="$scratch/go/cache" GOMODCACHE="$scratch/go/mod" GOPATH="$scratch/go" CGO_ENABLED=0
mkdir -p "$out/host"
tests="$top/Packages/DMKit/Tests/DMLinuxTests"
for name in files asker jail listen call; do (cd "$tests/$name" && GOOS=linux GOARCH=arm64 go build -trimpath -o "$out/$name" .); done
(cd "$top/Packages/DMMedia/Tests/DMMediaTests/video" && GOOS=linux GOARCH=arm64 go build -trimpath -o "$out/video" .)
# Its `tree` runs on the computer itself.
(cd "$tests/files" && GOOS=windows GOARCH=amd64 go build -trimpath -o "$out/host/files.exe" .)
# Another ed2k user, on this library.
library="$top/Packages/Ed2kKit/Binaries/windows-x64/indiumed2k.lib"
[ ! -f "$library" ] || x86_64-w64-mingw32-gcc -O2 -Wall -static -s -o "$out/host/peer.exe" "$top/Windows/test/peer.c" "$library"
# For the player.
cp "$top/AppTests/Site/pages/film.mp4" "$out/film.mp4"
bash "$top/Samples/indium-plugin-linux-fetch/build.sh" "$out/linux-fetch.zip"
ls -l "$out"
ssh -o BatchMode=yes "$WINDOWS" 'powershell -NoProfile -Command "New-Item -ItemType Directory -Force C:\indium\guests\host | Out-Null"'
scp -q -r -o BatchMode=yes "$out"/* "$WINDOWS:C:/indium/guests/"
