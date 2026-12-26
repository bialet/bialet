#!/usr/bin/env bash
# Build the pinned mimalloc 2.x static archive and install it to /usr/local.
#
# Pinned to the 2.x line on purpose: mimalloc 3.x reserves its arena eagerly
# (about 1 GiB of address space), and an HTTP child is confined by bialet's
# default RLIMIT_AS of 128 MB, so a 3.x build cannot grow its stack or heap in
# a request and dies in the Wren compiler. 2.x sizes the reservation small
# enough to fit. Also matches the 2.x that jammy and noble ship for the Debian
# package.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

MIMALLOC_COMMIT="${MIMALLOC_COMMIT:-9593e865ea9e984d7b19fe216b750cb9bdb35d2d}"
SRC="$CACHE_DIR/mimalloc-$MIMALLOC_COMMIT"
mkdir -p "$CACHE_DIR"

if [ ! -d "$SRC/.git" ] || [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$MIMALLOC_COMMIT" ]; then
  rm -rf "$SRC"
  git init -q "$SRC"
  git -C "$SRC" fetch -q --depth 1 https://github.com/microsoft/mimalloc.git "$MIMALLOC_COMMIT"
  git -C "$SRC" checkout -q FETCH_HEAD
fi
test "$(git -C "$SRC" rev-parse HEAD)" = "$MIMALLOC_COMMIT"

OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
cmake -S "$SRC" -B "$OUT" \
  -DCMAKE_BUILD_TYPE=Release \
  -DMI_BUILD_SHARED=OFF \
  -DMI_BUILD_STATIC=ON \
  -DMI_BUILD_TESTS=OFF \
  -DMI_BUILD_TOOLS=OFF \
  -DMI_BUILD_OBJECT=OFF \
  -DMI_INSTALL_TOPLEVEL=ON \
  -DCMAKE_INSTALL_PREFIX=/usr/local
cmake --build "$OUT" --parallel "$JOBS"
$SUDO cmake --install "$OUT"
