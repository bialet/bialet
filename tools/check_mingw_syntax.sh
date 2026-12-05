#!/bin/bash
#
# Windows syntax check without a Windows host.
#
# `tools/crosscompile.sh windows` produces the real binary inside Docker, but it
# downloads SQLite and builds OpenSSL (minutes) and needs a running Docker
# daemon. This script is the fast gate in between: it runs the MinGW compiler
# over every source file with -fsyntax-only, which catches the platform bugs
# that are cheap to introduce and expensive to discover in a release --
# unguarded POSIX calls, `long` assumptions under LLP64, ssize_t/socket types,
# and format specifiers.
#
# It is not a substitute for crosscompiling and running the suite under Wine
# (see AGENTS.md); it only proves the code compiles for _WIN32.
#
# Usage: tools/check_mingw_syntax.sh [compiler]
#
# Exits 0 when it passes, 1 on a compiler error, and 0 with a skip message when
# MinGW (or the SQLite/curl/OpenSSL headers) is not installed.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CC="${1:-x86_64-w64-mingw32-gcc}"

if ! command -v "$CC" >/dev/null 2>&1; then
  echo "check_mingw_syntax: $CC not found, skipping (install mingw-w64)"
  exit 0
fi

# Header search paths. Only the cross sysroot: Homebrew's macOS sqlite and
# OpenSSL headers used to be picked up here, and that made this gate pass on a
# tree the Windows build rejected (1.4.0 shipped with 'EINTR' undeclared and two
# -Wformat-truncation errors that only the target headers and -O2 exposed).
INCLUDES=()
CCDIR="$(dirname "$(command -v "$CC")")"
for dir in "$CCDIR/../x86_64-w64-mingw32/include" /usr/x86_64-w64-mingw32/include; do
  [[ -d "$dir" ]] && INCLUDES+=("-I$dir")
done

# Skip loudly instead of passing when the target headers are absent. This is an
# optional fast gate: a release must run the Docker crosscompile (AGENTS.md).
for header in sqlite3.h openssl/ssl.h; do
  if ! echo "#include <$header>" | "$CC" -E ${INCLUDES[@]+"${INCLUDES[@]}"} - >/dev/null 2>&1; then
    echo "check_mingw_syntax: Windows $header not found -- SKIPPED, not a pass." >&2
    echo "check_mingw_syntax: the release gate is tools/crosscompile.sh windows (or docker --platform linux/amd64)." >&2
    exit 0
  fi
done

# -Wno-deprecated-declarations: a newer OpenSSL header than the one the Windows
# release links (3.0.x) marks SSL_set1_host deprecated. The deprecation is a
# property of the local header, not of the Windows build.
# -O2 (not -fsyntax-only): -Wformat-truncation only fires with optimization, and
# it is one of the diagnostics the release sets -Werror on. -c to /dev/null
# keeps the check to compilation.
status=0
for src in "$ROOT_DIR"/src/*.c; do
  "$CC" -O2 -c -std=gnu17 -Wall -Wextra -Werror \
    -Wno-deprecated-declarations -DHAVE_SSL ${INCLUDES[@]+"${INCLUDES[@]}"} \
    "$src" -o /dev/null || status=1
done

if [[ $status -ne 0 ]]; then
  echo "check_mingw_syntax: Windows syntax check failed" >&2
  exit 1
fi
echo "check_mingw_syntax: all sources compile for _WIN32"
