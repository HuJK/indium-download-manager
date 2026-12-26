#!/bin/bash
# On the Mac: builds the programs that the tests of DMKit and DMMedia run in containers (Go, for linux-arm64) and copies them to the Linux build
# machine, which has no Go. The tests find them there (INDIUM_GUESTS, Tests/DMLinuxTests/Guests.swift).
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="${INDIUM_LINUX_SCRATCH:-/Volumes/DATA/scratch/indium-linux}"
. "$scratch/machines"
out="$scratch/guests"
export GOCACHE="$scratch/go-cache" GOPATH="$scratch/go-path" GOTMPDIR="$scratch/tmp" TMPDIR="$scratch/tmp" GOPROXY=off GOTOOLCHAIN=local CGO_ENABLED=0
mkdir -p "$out" "$scratch/tmp"
tests="$top/Packages/DMKit/Tests/DMLinuxTests"
for name in files asker jail listen call; do (cd "$tests/$name" && GOOS=linux GOARCH=arm64 go build -trimpath -o "$out/$name" .); done
(cd "$top/Packages/DMMedia/Tests/DMMediaTests/video" && GOOS=linux GOARCH=arm64 go build -trimpath -o "$out/video" .)
# Its `tree` runs on the computer itself.
mkdir -p "$out/host" && (cd "$tests/files" && GOOS=linux GOARCH=amd64 go build -trimpath -o "$out/host/files" .)
bash "$top/Samples/indium-plugin-linux-fetch/build.sh" "$out/linux-fetch.zip"
rsync -a --delete "$out/" "$LINUX:${INDIUM_LINUX_HOME:-/root/indium/linux}/guests/"
