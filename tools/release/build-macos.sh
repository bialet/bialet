#!/usr/bin/env bash
# Build the macOS arm64 release binary. Shared by CI, the release workflow and
# the local release gate so all three compile the same tree the same way.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "build-macos: must run on macOS" >&2
  exit 1
fi
if [ "$(uname -m)" != "arm64" ]; then
  echo "build-macos: must run on arm64 (got $(uname -m)); the artifact is macos-arm64" >&2
  exit 1
fi

brew install openssl
cd "$ROOT_DIR"
make clean
make -j"$JOBS"
