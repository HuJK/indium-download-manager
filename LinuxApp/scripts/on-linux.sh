#!/bin/sh
# Copies this worktree to the Linux build machine and runs a script of this folder there: on-linux.sh NAME.sh [ARGUMENTS]
# The machine is in $INDIUM_LINUX_SCRATCH/machines (LINUX=user@host), not in the repository.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "${INDIUM_LINUX_SCRATCH:-/Volumes/DATA/scratch/indium-linux}/machines"
home=${INDIUM_LINUX_HOME:-/root/indium/linux}
name=$1
shift
ssh -o BatchMode=yes "$LINUX" "mkdir -p '$home/src'"
rsync -a --delete --exclude .git --exclude '.build*' --exclude DerivedData --exclude Vendor --exclude website --exclude .DS_Store \
    "$here/../../" "$LINUX:$home/src/"
exec ssh -o BatchMode=yes -o ServerAliveInterval=30 "$LINUX" "bash '$home/src/LinuxApp/scripts/$name' $*"
