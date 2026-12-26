#!/usr/bin/env bash
# Cross-compile the static Windows x86_64 binary with MinGW.
#
# SQLite and OpenSSL are built from pinned sources whose sha256 digests are
# checked here; the downloads are cached by digest so CI and the local gate do
# not fetch them on every run.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

SQLITE_YEAR=2024
SQLITE_VERSION=3460100
SQLITE_SHA256=77823cb110929c2bcb0f5d48e4833b5c59a8a6e40cdea3936b99e199dbbe5784
OPENSSL_VERSION=3.0.15
OPENSSL_SHA256=23c666d0edf20f14249b3d8f0368acaee9ab585b09e1de82107c66e1f3ec9533
PREFIX="${MINGW_PREFIX:-/usr/x86_64-w64-mingw32}"

apt_install gcc-mingw-w64-x86-64-posix gcc make unzip zip curl perl tar

SQLITE_ZIP="$CACHE_DIR/sqlite-amalgamation-$SQLITE_VERSION.zip"
OPENSSL_TAR="$CACHE_DIR/openssl-$OPENSSL_VERSION.tar.gz"
download_file "https://www.sqlite.org/$SQLITE_YEAR/sqlite-amalgamation-$SQLITE_VERSION.zip" "$SQLITE_ZIP" "$SQLITE_SHA256"
download_file "https://www.openssl.org/source/openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_TAR" "$OPENSSL_SHA256"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

unzip -q "$SQLITE_ZIP" -d "$WORK"
cd "$WORK/sqlite-amalgamation-$SQLITE_VERSION"
x86_64-w64-mingw32-gcc -c sqlite3.c -O2 -o sqlite3.o
x86_64-w64-mingw32-ar rcs libsqlite3.a sqlite3.o
$SUDO install -Dm644 libsqlite3.a "$PREFIX/lib/libsqlite3.a"
$SUDO install -Dm644 sqlite3.h sqlite3ext.h -t "$PREFIX/include/"

tar xf "$OPENSSL_TAR" -C "$WORK"
cd "$WORK/openssl-$OPENSSL_VERSION"
./Configure mingw64 --cross-compile-prefix=x86_64-w64-mingw32- \
  --prefix="$PREFIX" --libdir=lib no-shared no-tests >/dev/null
make -j"$JOBS" >/dev/null
$SUDO make install_sw >/dev/null

cd "$ROOT_DIR"
make clean
CC=x86_64-w64-mingw32-gcc make -j"$JOBS" static
