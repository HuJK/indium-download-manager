#!/usr/bin/env bash
# On the Linux build machine: tests what Linux has of its own in the gate that our libraries' files and connections go through.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
g++ -std=c++17 -g -O1 -Wall -Wextra -Wno-attributes -fvisibility=hidden -U_FORTIFY_SOURCE -o "$work/gate" "$INDIUM_ROOT/LinuxApp/test/gate.cpp" -lpthread
timeout 20 "$work/gate"
