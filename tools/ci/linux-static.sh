#!/usr/bin/env bash
# Build the static glibc release binary and run the whole suite against it.
# This is the release-linked configuration (mimalloc + static curl/sqlite), so
# tests run before the tag instead of on it.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

cd "$ROOT_DIR"
./tools/release/build-linux.sh
make check
