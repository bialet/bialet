#!/bin/bash
#
# Windows syntax check without a Windows host.
#
# `tools/crosscompile.sh windows` produces the real binary inside Docker, but it
# downloads SQLite and builds OpenSSL (minutes) and needs a running Docker
# daemon. This script is the fast gate in between: it runs the MinGW compiler
# over every source file with -c, which catches the platform bugs that are
# cheap to introduce and expensive to discover in a release -- unguarded POSIX
# calls, `long` assumptions under LLP64, ssize_t/socket types, and format
# specifiers.
#
# It is not a substitute for crosscompiling and running the suite under Wine
# (see AGENTS.md); it only proves the code compiles for _WIN32.
#
# Usage: tools/check_mingw_syntax.sh [--require] [compiler]
#
# Exit codes:
#   0  every source compiles for _WIN32, or (without --require) the check was
#      skipped because MinGW or the target headers are not installed
#   1  a compiler error, or --require was given and a prerequisite is missing
#
# Without --require a missing toolchain or missing sqlite3.h/openssl/ssl.h is a
# clean skip, which is what a laptop without mingw-w64 should get. CI passes
# --require (make check-mingw MINGW_CHECK_ARGS=--require): a skip there would
# report a green job that compiled nothing, which is exactly how 1.4.0 shipped
# with Windows-only warnings. Install the headers with tools/mingw_headers.sh.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

REQUIRE=0
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --require) REQUIRE=1 ;;
    -h | --help)
      echo "Usage: tools/check_mingw_syntax.sh [--require] [compiler]"
      echo
      echo "--require  fail when the compiler or the target headers are missing"
      echo "           instead of skipping. CI uses this; a laptop does not."
      exit 0
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
done

CC="x86_64-w64-mingw32-gcc"
if [[ ${#ARGS[@]} -gt 0 ]]; then
  CC="${ARGS[0]}"
fi

# --require turns a skip into a failure. Everything that would otherwise skip
# goes through here so there is one message shape and one exit code.
missing() {
  if [[ $REQUIRE -eq 1 ]]; then
    echo "check_mingw_syntax: $1 -- required, refusing to skip." >&2
    echo "check_mingw_syntax: tools/mingw_headers.sh installs the pinned SQLite and OpenSSL headers;" >&2
    echo "check_mingw_syntax: install gcc-mingw-w64-x86-64-posix for the compiler." >&2
    exit 1
  fi
  echo "check_mingw_syntax: $1 -- SKIPPED, not a pass." >&2
  echo "check_mingw_syntax: the release gate is tools/crosscompile.sh windows (or docker --platform linux/amd64)." >&2
  exit 0
}

if ! command -v "$CC" >/dev/null 2>&1; then
  missing "the compiler $CC is not installed (install mingw-w64)"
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

for header in sqlite3.h openssl/ssl.h; do
  if ! echo "#include <$header>" | "$CC" -E ${INCLUDES[@]+"${INCLUDES[@]}"} - >/dev/null 2>&1; then
    missing "Windows $header not found"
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
