#!/usr/bin/env bash
# CI arm64 leg: build the release arm64 binary and run the suite on it.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

cd "$ROOT_DIR"
./tools/release/build-linux.sh
make check
