#!/usr/bin/env bash
# Fast Windows compile check: every source with -c for _WIN32, headers only.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

apt_install gcc-mingw-w64-x86-64-posix build-essential curl unzip perl make

cd "$ROOT_DIR"
SUDO="$SUDO" ./tools/mingw_headers.sh
make check-mingw MINGW_CHECK_ARGS=--require
