#!/usr/bin/env bash
# Build the static musl release archive and smoke-test it on clean Alpine.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

cd "$ROOT_DIR"
./tools/release/build-musl.sh
./tools/ci/smoke-musl.sh
