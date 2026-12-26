#!/usr/bin/env bash
# AddressSanitizer + UndefinedBehaviorSanitizer over the in-process suite, plus
# the documentation example validation.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

apt_install build-essential libsqlite3-dev libcurl4-openssl-dev libssl-dev \
  pkg-config python3 curl tzdata

cd "$ROOT_DIR"
make clean
make -j"$JOBS" \
  EXTRA_CFLAGS="-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer" \
  EXTRA_LDFLAGS="-fsanitize=address,undefined"
ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 \
  UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 \
  ./build/bialet -T tests
python3 tools/check_docs_examples.py --binary ./build/bialet --docs docs
