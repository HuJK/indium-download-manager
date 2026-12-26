#!/bin/bash
# Builds the component probe.wasm: Go, by way of componentize-go, which puts WASI 0.2 underneath and 0.3 beside it.
#   COMPONENTIZE_GO  the tool (default: from PATH)
#   GOROOT           a Go with runtime.wasiOnIdle (https://github.com/golang/go/pull/76775); componentize-go fetches one
#                    when `go` is another
# The bindings (every folder with a wit_bindings.go, and wit_exports.go) are made anew, and not kept in the repository.
set -euo pipefail
cd "$(dirname "$0")"
[ -z "${GOROOT:-}" ] || export PATH="$GOROOT/bin:$PATH"
tool=("${COMPONENTIZE_GO:-componentize-go}" -d ../../../../../../Wasm/wit -d wit -w indium:plugin/daemon-program -w probe:go/system)
"${tool[@]}" bindings --format
GOFLAGS="-trimpath -ldflags=-s=true" "${tool[@]}" build -o probe.wasm
