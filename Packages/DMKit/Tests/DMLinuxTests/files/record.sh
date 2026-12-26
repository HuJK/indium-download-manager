#!/bin/bash
# record.sh [seeds]: writes linux.txt, what a real Linux says to each seed's operations, and pipes.txt, what it says of named
# pipes (LinuxRootTests). Needs Go and Docker
# (DOCKER="docker --context ..." for another than the default one), with an image that is there: IMAGE.
#
# To see where a container's file system differs, print what `files run` says here and there, and compare.
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
mkdir -p "$work/bin"
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o "$work/bin/files" .
go run . tree "$work/w"
all="$work.tar"
trap 'rm -rf "${work:?}" "${all:?}"' EXIT
COPYFILE_DISABLE=1 tar --no-xattrs --uid 0 --gid 0 -cf "$all" -C "$work" .
${DOCKER:-docker} run --rm -i -v /v "${IMAGE:-ubuntu:24.04}" bash -ec '
    mkdir /tmp/all /v/p; tar -xf - -C /tmp/all
    /tmp/all/bin/files pipes /v/p' < "$all" > pipes.txt
${DOCKER:-docker} run --rm -i -v /v "${IMAGE:-ubuntu:24.04}" bash -ec '
    mkdir /tmp/all; tar -xf - -C /tmp/all
    for seed in $(seq '"${1:-8}"'); do
        rm -rf /v/w; cp -a /tmp/all/w /v/w
        echo "$seed $( (/tmp/all/bin/files run /v/w $seed 2000; /tmp/all/bin/files state /v/w) | sha256sum | cut -d" " -f1)"
    done' < "$all" > linux.txt
cat pipes.txt linux.txt
