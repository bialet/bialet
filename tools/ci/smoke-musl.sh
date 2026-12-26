#!/usr/bin/env bash
# Smoke-test the built musl archive on a clean Alpine system: the build
# container is not the target, and a glibc archive fails to start here.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

# On an Apple Silicon host the amd64 image runs through Rosetta, which cannot
# mmap its translation cache inside the default RLIMIT_AS (128 MB). Raise the
# worker limits only for that emulated run; x86_64 CI runs with the defaults.
SMOKE_LIMITS=""
if [ "$(uname -m)" != "x86_64" ]; then
  SMOKE_LIMITS="-m 8192 -M 16384"
fi
docker run --rm --platform linux/amd64 -e SMOKE_LIMITS="$SMOKE_LIMITS" \
  -v "$ROOT_DIR/dist:/dist:ro" alpine:3.25 sh -c '
  set -e
  tar xzf /dist/*.tar.gz -C /tmp
  /tmp/bialet -v
  apk add --no-cache --quiet curl >/dev/null
  mkdir -p /app
  printf "<h1>bialet-musl-smoke</h1>" > /app/index.html
  /tmp/bialet $SMOKE_LIMITS -h 127.0.0.1 -p 7111 -l /tmp/log /app > /dev/null 2>&1 &
  for _ in $(seq 1 50); do
    curl -fsS http://127.0.0.1:7111/ 2>/dev/null \
      | grep -q bialet-musl-smoke && break
    sleep 0.2
  done
  curl -fsS http://127.0.0.1:7111/ | grep -q bialet-musl-smoke
  echo "musl smoke test passed"
'
