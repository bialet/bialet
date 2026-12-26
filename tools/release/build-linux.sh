#!/usr/bin/env bash
# Build the static glibc release binary (and its static mimalloc) for the
# host architecture. Used by the release build job and by CI on x86_64 and
# arm64 so the tagged artifact is built by exactly the script CI tested.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

apt_install build-essential libsqlite3-dev libcurl4-openssl-dev libssl-dev \
  libnghttp2-dev libidn2-dev librtmp-dev libssh-dev libpsl-dev \
  libkrb5-dev libldap2-dev libbrotli-dev libzstd-dev zlib1g-dev \
  libgnutls28-dev libsasl2-dev sqlite3 cmake git pkg-config python3 curl tzdata

cd "$ROOT_DIR"
make clean
make check-wren-inc
./tools/release/build-mimalloc.sh
make -j"$JOBS" static MIMALLOC=1 MIMALLOC_LIBS="-L/usr/local/lib -lmimalloc"
