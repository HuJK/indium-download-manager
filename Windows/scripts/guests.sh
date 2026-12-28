#!/usr/bin/env bash
# Builds the programs that the tests of DMKit and DMMedia run in containers (Go, for linux-arm64) and copies them to C:\indium\guests on the Windows
# machine that runs the tests (cpu.sh), which has no Go. The tests find them there (Tests/DMLinuxTests/Guests.swift).
set -eu
top=$(cd "$(dirname "$0")/../.." && pwd)
. "$top/Windows/scripts/cpu.sh"
runner
out="$scratch/guests"
export GOCACHE="$shared/go/cache" GOMODCACHE="$shared/go/mod" GOPATH="$shared/go" CGO_ENABLED=0
mkdir -p "$out/host"
tests="$top/Packages/DMKit/Tests/DMLinuxTests"
for name in files asker jail listen call; do (cd "$tests/$name" && GOOS=linux GOARCH=arm64 go build -trimpath -o "$out/$name" .); done
(cd "$top/Packages/DMMedia/Tests/DMMediaTests/video" && GOOS=linux GOARCH=arm64 go build -trimpath -o "$out/video" .)
# Its `tree` runs on the computer itself.
(cd "$tests/files" && GOOS=windows GOARCH=$go go build -trimpath -o "$out/host/files.exe" .)
# Another ed2k user, on this library.
library="$top/Packages/Ed2kKit/Binaries/$platform/indiumed2k.lib"
[ ! -f "$library" ] || $tool-gcc -O2 -Wall -static -s -o "$out/host/peer.exe" "$top/Windows/test/peer.c" "$library"
# For the player.
cp "$top/AppTests/Site/pages/film.mp4" "$out/film.mp4"
bash "$top/Samples/indium-plugin-linux-fetch/build.sh" "$out/linux-fetch.zip"
ls -l "$out"
ssh "${runs_with[@]}" "$runs_on" 'powershell -NoProfile -Command "New-Item -ItemType Directory -Force C:\indium\guests\host | Out-Null"'
scp -q -r "${runs_with[@]}" "$out"/* "$runs_on:C:/indium/guests/"
