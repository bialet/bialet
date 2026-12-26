#!/usr/bin/env bash
# Build the static musl release archive inside the pinned Alpine image.
# Forces linux/amd64 so the archive has the same architecture locally on an
# Apple Silicon Mac as it does on the x86_64 CI runner.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

VERSION="$(sed -n 's/^#define BIALET_VERSION "\(.*\)"/\1/p' "$ROOT_DIR/src/bialet.h")"
REF_NAME="${REF_NAME:-v$VERSION}"
export REF_NAME
rm -rf "$ROOT_DIR/dist"
mkdir -p "$ROOT_DIR/dist"

docker run --rm --platform "${MUSL_PLATFORM:-linux/amd64}" \
  -e REF_NAME="${REF_NAME}" \
  -v "$ROOT_DIR:/src:ro" -v "$ROOT_DIR/dist:/out" \
  alpine:3.25 sh -c '
    set -e
    apk add --no-cache --quiet build-base \
      sqlite-dev sqlite-static \
      curl-dev curl-static \
      openssl-dev openssl-libs-static \
      zlib-dev zlib-static \
      libidn2-static libunistring-static \
      nghttp2-static brotli-static zstd-static \
      libpsl-static c-ares-dev \
      tar file >/dev/null
    # copy: make would otherwise drop .o files into the read-only mount
    mkdir /w
    tar -C /src -cf - . | tar -C /w -xf -
    cd /w
    make clean >/dev/null 2>&1
    make -j"$(nproc)" static-musl
    file build/bialet | grep -qE "statically linked|static-pie linked"
    tar czf "/out/bialet-${REF_NAME}-linux-x86_64-musl.tar.gz" -C build bialet
  '
