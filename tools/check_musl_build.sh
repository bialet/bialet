#!/bin/bash
#
# musl/Alpine build check without a build host.
#
# The Docker image (`Dockerfile`, `alpine:latest`) and the `-musl` release
# archive are built against musl, while `make` and the full test suite run
# against glibc. GCC's warnings are not identical between the two: 1.3.0 and
# 1.4.0 both reached the tag with `-Wformat-truncation` errors that only the
# musl headers exposed, so the release failed in the `Docker image` job after
# the tag was already public.
#
# This is the fast gate in between: it compiles the whole tree in the pinned
# Alpine image with the release warning set (-Werror is already in CFLAGS), and
# stops there. It is not a substitute for `docker build .` or the suite; it
# proves the code compiles for musl.
#
# Usage: tools/check_musl_build.sh [--require] [image]
#
# Exit codes:
#   0  every source compiles against musl, or (without --require) the check was
#      skipped because Docker is not available
#   1  a compiler error, or --require was given and Docker is missing
#
# Without --require a missing Docker daemon is a clean skip, which is what a
# laptop without Docker should get. CI passes --require (make check-musl
# MUSL_CHECK_ARGS=--require): a skip there would report a green job that
# compiled nothing, which is how 1.4.0 shipped with a broken Docker image.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

REQUIRE=0
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --require) REQUIRE=1 ;;
    -h | --help)
      echo "Usage: tools/check_musl_build.sh [--require] [image]"
      echo
      echo "--require  fail when Docker is missing instead of skipping."
      echo "           CI uses this; a laptop does not."
      exit 0
      ;;
    *) ARGS+=("$arg") ;;
  esac
done

# Pinned to the release image so this gate and the shipped artifact agree.
# `alpine:latest` in the Dockerfile follows it; the release notes explain why
# 3.25 and not edge (curl's LTO bytecode, 3.22's untyped-enum check).
IMAGE="alpine:3.25"
if [[ ${#ARGS[@]} -gt 0 ]]; then
  IMAGE="${ARGS[0]}"
fi

missing() {
  if [[ $REQUIRE -eq 1 ]]; then
    echo "check_musl_build: $1 -- required, refusing to skip." >&2
    echo "check_musl_build: start Docker (on macOS: open -a Docker) and retry." >&2
    exit 1
  fi
  echo "check_musl_build: $1 -- SKIPPED, not a pass." >&2
  echo "check_musl_build: the release gate is the Docker image job in release.yml." >&2
  exit 0
}

if ! command -v docker >/dev/null 2>&1; then
  missing "docker is not installed"
fi
if ! docker info >/dev/null 2>&1; then
  missing "the Docker daemon is not running"
fi

# The tree is mounted read-only and copied: `make clean` has to run inside the
# copy, because it deletes every _db.sqlite3 under the tree and the host's
# build/ holds Mach-O objects the container cannot link (see AGENTS.md).
if ! docker run --rm -v "$ROOT_DIR:/src:ro" "$IMAGE" sh -c '
  set -e
  apk add --no-cache --quiet build-base sqlite-dev curl-dev openssl-dev >/dev/null
  mkdir /w && cp -a /src/. /w && cd /w
  make clean >/dev/null 2>&1
  make -j"$(nproc)"
'; then
  echo "check_musl_build: musl build failed" >&2
  exit 1
fi
echo "check_musl_build: all sources compile against musl ($IMAGE)"
