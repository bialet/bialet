#!/bin/bash
#
# Install the pinned SQLite and OpenSSL headers for the MinGW target.
#
# tools/check_mingw_syntax.sh compiles every source with -c and never links, so
# it needs the target headers and nothing else. This script downloads the same
# pinned sources the Windows release builds from (see .github/workflows/
# release.yml, job build-windows), verifies the same sha256 digests, and
# installs only the headers into /usr/x86_64-w64-mingw32/include.
#
# release.yml still does the full job for the real binary: it compiles
# libsqlite3.a and runs OpenSSL's `make install_sw` before cross-compiling
# bialet. This script is headers-only on purpose, so the CI syntax gate stays
# near a minute instead of five. Never reuse it to build a release binary.
#
# Usage: tools/mingw_headers.sh
#
# Needs curl, unzip, perl and make, the MinGW cross compiler, and sudo (or
# SUDO= with a writable MINGW_PREFIX) for the install. Tested on
# ubuntu-22.04/24.04.

set -euo pipefail

SQLITE_YEAR=2024
SQLITE_VERSION=3460100
SQLITE_SHA256=77823cb110929c2bcb0f5d48e4833b5c59a8a6e40cdea3936b99e199dbbe5784

OPENSSL_VERSION=3.0.15
OPENSSL_SHA256=23c666d0edf20f14249b3d8f0368acaee9ab585b09e1de82107c66e1f3ec9533

# Where the cross toolchain looks by default; keep in sync with the include
# paths probed by tools/check_mingw_syntax.sh.
PREFIX="${MINGW_PREFIX:-/usr/x86_64-w64-mingw32}"
# `SUDO=`, not `${SUDO:-sudo}`: an empty SUDO has to mean "no sudo", for a
# writable MINGW_PREFIX. When unset, root containers run without sudo.
if [ -z "${SUDO+x}" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
  else
    SUDO="sudo"
  fi
fi

require() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "mingw_headers: $1 not found" >&2
    echo "mingw_headers: install it (on Debian/Ubuntu: gcc-mingw-w64-x86-64-posix build-essential curl unzip perl)" >&2
    exit 1
  fi
}

require curl
require unzip
require perl
require make
require x86_64-w64-mingw32-gcc

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
cd "$WORK_DIR"

# sha256sum on Linux (the CI runner and the release host); shasum on macOS, so
# this can also be exercised on a dev machine. Both are given the same
# "<digest>  <file>" line, so the check itself is identical.
if command -v sha256sum >/dev/null 2>&1; then
  verify_sha256() { sha256sum -c -; }
else
  verify_sha256() { shasum -a 256 -c -; }
fi

echo "mingw_headers: installing Windows headers into $PREFIX/include"

# ── SQLite ─────────────────────────────────────────────────────
# The amalgamation zip carries sqlite3.h and sqlite3ext.h ready to install;
# nothing here compiles sqlite3.c.
sqlite_zip="sqlite-amalgamation-$SQLITE_VERSION.zip"
echo "mingw_headers: downloading $sqlite_zip"
curl -fsSLO "https://www.sqlite.org/$SQLITE_YEAR/$sqlite_zip"
echo "$SQLITE_SHA256  $sqlite_zip" | verify_sha256
unzip -q "$sqlite_zip"
$SUDO mkdir -p "$PREFIX/include"
$SUDO install -m644 "sqlite-amalgamation-$SQLITE_VERSION/sqlite3.h" \
  "sqlite-amalgamation-$SQLITE_VERSION/sqlite3ext.h" "$PREFIX/include/"

# ── OpenSSL ────────────────────────────────────────────────────
# Configure turns the .h.in templates into real headers and `make
# build_generated` fills in the generated ones (opensslv.h, opensslconf.h,
# configuration.h, ...). That is seconds, where `make` alone would compile the
# whole library. Linking never happens, so no libraries are installed.
openssl_tar="openssl-$OPENSSL_VERSION.tar.gz"
echo "mingw_headers: downloading $openssl_tar"
curl -fsSLO "https://www.openssl.org/source/$openssl_tar"
echo "$OPENSSL_SHA256  $openssl_tar" | verify_sha256
tar xf "$openssl_tar"

(
  cd "openssl-$OPENSSL_VERSION"
  # Same target and options as release.yml, minus everything that builds or
  # installs a library.
  ./Configure mingw64 --cross-compile-prefix=x86_64-w64-mingw32- \
    --prefix="$PREFIX" --libdir=lib no-shared no-tests
  make build_generated
  $SUDO mkdir -p "$PREFIX/include/openssl"
  $SUDO install -m644 include/openssl/*.h "$PREFIX/include/openssl/"
)

# The gate is only real if the headers resolve through the cross compiler, so
# prove it here instead of failing later inside the syntax check.
for header in sqlite3.h openssl/ssl.h; do
  if ! echo "#include <$header>" |
    x86_64-w64-mingw32-gcc -E -I"$PREFIX/include" - >/dev/null 2>&1; then
    echo "mingw_headers: Windows $header is still not visible to x86_64-w64-mingw32-gcc" >&2
    exit 1
  fi
done

echo "mingw_headers: SQLite $SQLITE_VERSION and OpenSSL $OPENSSL_VERSION headers installed"
