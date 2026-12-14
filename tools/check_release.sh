#!/usr/bin/env bash
# Runs every check the CI and release workflows run, locally, before a tag.
#
# The tag is public the moment it is pushed and the release workflow runs after
# it; a failure there is a patch release, not a reset. This script exists because
# 1.4.5 and 1.4.6 were tagged after a partial local gate: the Wine suite and the
# GCC sanitizer build had never run on the machine that tagged them.
#
# Usage: tools/check_release.sh [--skip-windows] [--skip-amd64]
#
# Requires Docker (started) for the cross-platform jobs and MinGW for the fast
# syntax gate. Each job prints its own summary; the script exits non-zero if any
# of them failed. Expect this to take 30-60 minutes on an Apple Silicon machine
# (the x86_64 images are emulated).
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAILED=()
SKIP_WINDOWS=0
SKIP_AMD64=0

for arg in "$@"; do
  case "$arg" in
    --skip-windows) SKIP_WINDOWS=1 ;;
    --skip-amd64)   SKIP_AMD64=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

note() { printf '\n=== %s ===\n' "$*"; }
record() { # name status
  if [ "$2" -ne 0 ]; then
    FAILED+=("$1")
    printf 'FAIL  %s\n' "$1"
  else
    printf 'ok    %s\n' "$1"
  fi
}

if ! docker info >/dev/null 2>&1; then
  echo "Docker is not running; the cross-platform jobs cannot run." >&2
  echo "Start Docker Desktop, then run this script again." >&2
  exit 2
fi

# The gate must describe a commit, not a dirty working tree: the marker it
# writes is what the pre-push hook trusts for the tag. Commit first.
if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
  echo "The working tree is not clean; commit the release commit first." >&2
  git -C "$ROOT" status --short >&2
  exit 2
fi
RELEASE_SHA="$(git -C "$ROOT" rev-parse HEAD)"

# ── macOS host: the same two commands the release skill runs ────────────────
note "macOS host: make check + check-mingw"
( cd "$ROOT" && make clean && make -j"$(sysctl -n hw.ncpu)" && make check && make check-mingw )
record "macOS host (make check, check-mingw)" $?

# ── Linux arm64: build, full HTTP suite, in-process suite ───────────────────
note "Linux arm64 suite (ubuntu:22.04)"
docker run --rm --platform linux/arm64 \
  -e DEBIAN_FRONTEND=noninteractive -e TZ=UTC \
  -v "$ROOT:/src:ro" ubuntu:22.04 bash -c '
  set -e
  apt-get update -qq
  apt-get install -y -qq build-essential libsqlite3-dev libcurl4-openssl-dev \
    libssl-dev python3 curl sqlite3 tzdata >/dev/null
  mkdir /w && cp -a /src/. /w && cd /w
  make clean && make -j4
  ./tests/run.sh ./build/bialet 127.0.0.1 7712
  ./build/bialet -T tests'
record "Linux arm64 (run.sh + -T)" $?

# ── Linux x86_64: build, full HTTP suite, in-process suite ──────────────────
if [ "$SKIP_AMD64" -eq 0 ]; then
  note "Linux x86_64 suite (ubuntu:24.04, emulated on Apple Silicon)"
  # On an Apple Silicon Mac this leg runs through Rosetta, which cannot mmap
  # its translation cache inside the default RLIMIT_AS (128 MB): every HTTP
  # worker would restart-loop before serving, which is emulation, not a bug.
  # The limits themselves are exercised natively by the arm64 leg above and by
  # CI; here they are raised so the suite can run.
  docker run --rm --platform linux/amd64 \
    -v "$ROOT:/src:ro" ubuntu:24.04 bash -c '
    set -e
    apt-get update -qq
    apt-get install -y -qq build-essential libsqlite3-dev libcurl4-openssl-dev \
      libssl-dev python3 curl sqlite3 >/dev/null
    mkdir /w && cp -a /src/. /w && cd /w
    make clean && make -j4
    TEST_SERVER_EXTRA_ARGS="-m 8192 -M 16384" \
      ./tests/run.sh ./build/bialet 127.0.0.1 7711
    ./build/bialet -T tests'
  record "Linux x86_64 (run.sh + -T)" $?
else
  note "Linux x86_64 suite skipped (--skip-amd64)"
fi

# ── musl (Alpine): the archive the release ships ────────────────────────────
note "Linux musl build (alpine:3.25)"
( cd "$ROOT" && make check-musl )
record "Linux musl (check-musl)" $?

# ── Sanitizers: the exact CI job (GCC on ubuntu:24.04) ─────────────────────
note "Sanitizers (ASan + UBSan, GCC, ubuntu:24.04)"
docker run --rm --platform linux/amd64 -v "$ROOT:/src:ro" ubuntu:24.04 bash -c '
  set -e
  apt-get update -qq
  apt-get install -y -qq build-essential libsqlite3-dev libcurl4-openssl-dev \
    libssl-dev pkg-config python3 curl >/dev/null
  mkdir /w && cp -a /src/. /w && cd /w
  make clean
  make -j4 \
    EXTRA_CFLAGS="-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer" \
    EXTRA_LDFLAGS="-fsanitize=address,undefined"
  ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 \
    UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 \
    ./build/bialet -T tests
  python3 tools/check_docs_examples.py --binary ./build/bialet --docs docs'
record "Sanitizers (GCC ASan+UBSan)" $?

# ── Windows: the static .exe and the suite under Wine ───────────────────────
if [ "$SKIP_WINDOWS" -eq 0 ]; then
  note "Windows x86_64 (MinGW static build + Wine suite)"
  docker run --rm --privileged --platform linux/amd64 \
    -v "$ROOT:/src:ro" ubuntu:22.04 bash -c '
    set -e
    apt-get update -qq
    apt-get install -y -qq gcc-mingw-w64-x86-64-posix gcc make unzip curl perl \
      wine64 lsof >/dev/null
    cd /tmp
    curl -fsSLO https://www.sqlite.org/2024/sqlite-amalgamation-3460100.zip
    unzip -q sqlite-amalgamation-3460100.zip
    cd sqlite-amalgamation-3460100
    x86_64-w64-mingw32-gcc -c sqlite3.c -O2 -o sqlite3.o
    x86_64-w64-mingw32-ar rcs libsqlite3.a sqlite3.o
    install -Dm644 libsqlite3.a /usr/x86_64-w64-mingw32/lib/libsqlite3.a
    install -Dm644 sqlite3.h sqlite3ext.h -t /usr/x86_64-w64-mingw32/include/
    cd /tmp
    curl -fsSLO https://www.openssl.org/source/openssl-3.0.15.tar.gz
    tar xf openssl-3.0.15.tar.gz
    cd openssl-3.0.15
    ./Configure mingw64 --cross-compile-prefix=x86_64-w64-mingw32- \
      --prefix=/usr/x86_64-w64-mingw32 --libdir=lib no-shared no-tests >/dev/null
    make -j4 >/dev/null
    make install_sw >/dev/null
    mkdir /w && cp -a /src/. /w && cd /w
    make clean && CC=x86_64-w64-mingw32-gcc make static
    mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
    # binfmt_misc belongs to the Docker VM, not the container: a previous run
    # (or another tool) may have registered WinePE already, and writing the
    # entry again fails with EEXIST. Reuse it instead of aborting.
    if [ ! -e /proc/sys/fs/binfmt_misc/WinePE ]; then
      echo ":WinePE:M::MZ::/usr/bin/wine64:" > /proc/sys/fs/binfmt_misc/register
    fi
    # Create the Wine prefix up front. The first wine invocation initialises it,
    # and on this emulated runner that can take longer than the startup in the suite
    # wait, which then reports "server port never came up" with no test running.
    WINEDEBUG=-all wineboot -u >/dev/null 2>&1 || true
    WINEDEBUG=-all ./tests/run.sh ./build/bialet.exe 127.0.0.1 7221'
  record "Windows x86_64 (Wine suite)" $?
else
  note "Windows suite skipped (--skip-windows)"
fi

printf '\n================ summary ================\n'
if [ "${#FAILED[@]}" -eq 0 ]; then
  # Only a fully green run writes the marker the pre-push hook requires, and
  # it names the exact commit the tag must point at.
  printf 'sha=%s\nepoch=%s\n' "$RELEASE_SHA" "$(date +%s)" \
    > "$ROOT/.git/bialet-release-gate"
  echo "All local release gates passed for $RELEASE_SHA."
  echo "Marker written: .git/bialet-release-gate"
  exit 0
fi
printf 'Failed gates:\n'
for f in "${FAILED[@]}"; do printf '  - %s\n' "$f"; done
exit 1
