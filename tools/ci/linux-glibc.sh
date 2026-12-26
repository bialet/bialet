#!/usr/bin/env bash
# CI matrix leg: build and run `make check` on an Ubuntu host. CC selects the
# compiler (the matrix sets gcc/clang); everything else is shared with the
# other CI legs and the local gate.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

apt_install build-essential clang libsqlite3-dev libcurl4-openssl-dev \
  libssl-dev pkg-config python3 curl sqlite3 tzdata

cd "$ROOT_DIR"
make clean
make -j"$JOBS"
make check
