#!/usr/bin/env bash
# Runs every CI job locally, with the same scripts CI calls, before a tag.
#
# The tag is public the moment it is pushed, so a failure on it costs a patch
# release. Each job below is a tools/ci/*.sh script; .github/workflows/ci.yml
# invokes the same script with the same base image/toolchain. If a job is
# added or changed in CI, add or change the script here too.
#
# Usage: tools/check_release.sh
#
# Requires Docker (started). Linux jobs run in the same base images as CI:
# x86_64 through emulation on Apple Silicon, arm64 natively. Expect this to
# take a while; it covers the whole matrix.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAILED=()
CACHE_HOST="${BIALET_CI_CACHE:-$HOME/.cache/bialet-ci}"
mkdir -p "$CACHE_HOST"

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
  echo "Docker is not running; the CI jobs cannot run." >&2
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

# On an Apple Silicon Mac the x86_64 legs run through Rosetta, which cannot
# mmap its translation cache inside the default RLIMIT_AS (128 MB): every HTTP
# worker would restart-loop before serving. Raise the limits for those
# emulated runs only; the arm64 and macOS legs above run natively.
EMULATED_AMD64_ENV=(-e TEST_SERVER_EXTRA_ARGS="-m 8192 -M 16384")

docker_job() { # label platform image script [extra docker args...]
  local label="$1" platform="$2" image="$3" script="$4"
  shift 4
  note "$label"
  docker run --rm --platform "$platform" \
    -e DEBIAN_FRONTEND=noninteractive -e TZ=UTC \
    -e BIALET_CI_CACHE=/cache \
    -v "$ROOT:/src:ro" -v "$CACHE_HOST:/cache" \
    "$@" "$image" bash -c '
      set -e
      mkdir /w && cp -a /src/. /w && cd /w
      ./"$0"
    ' "$script"
  record "$label" $?
}

host_job() { # label script
  local label="$1" script="$2"
  note "$label"
  ( cd "$ROOT" && "./$script" )
  record "$label" $?
}

# ── macOS arm64 ─────────────────────────────────────────────────────────────
# GitHub's hosted macOS arm64 runners regularly cancel queued jobs after 15
# minutes without starting a step ("not acquired by Runner of type hosted"),
# so macOS is tested here on the host rather than in ci.yml. The release
# workflow still builds the macOS artifact on macos-latest.
host_job "macOS arm64 (make check)" "tools/ci/macos.sh"

# ── Linux x86_64 matrix ────────────────────────────────────────────────────
for leg in \
  "gcc ubuntu-22.04 ubuntu:22.04 gcc" \
  "gcc ubuntu-24.04 ubuntu:24.04 gcc" \
  "clang ubuntu-22.04 ubuntu:22.04 clang"; do
  read -r cc ubuntu image compiler <<< "$leg"
  docker_job "Test ($cc, $ubuntu)" "linux/amd64" "$image" "tools/ci/linux-glibc.sh" \
    "${EMULATED_AMD64_ENV[@]}" -e CC="$compiler"
done

# ── Linux arm64 ────────────────────────────────────────────────────────────
docker_job "Test (gcc, ubuntu-22.04-arm)" "linux/arm64" "ubuntu:22.04" \
  "tools/ci/linux-arm64.sh"

# ── Linux static release configuration ─────────────────────────────────────
docker_job "Linux x86_64 (static, mimalloc)" "linux/amd64" "ubuntu:22.04" \
  "tools/ci/linux-static.sh" "${EMULATED_AMD64_ENV[@]}"

# ── Sanitizers ─────────────────────────────────────────────────────────────
docker_job "Sanitizers (ASan + UBSan)" "linux/amd64" "ubuntu:24.04" \
  "tools/ci/sanitizers.sh"

# ── Windows ────────────────────────────────────────────────────────────────
docker_job "Windows syntax (MinGW)" "linux/amd64" "ubuntu:22.04" \
  "tools/ci/mingw-syntax.sh"
docker_job "Windows x86_64 (Wine suite)" "linux/amd64" "ubuntu:22.04" \
  "tools/ci/windows-wine.sh" --privileged

# ── musl (Alpine) and Docker image ─────────────────────────────────────────
host_job "Linux musl (Alpine)" "tools/ci/musl.sh"
host_job "Docker image" "tools/ci/docker-image.sh"

printf '\n================ summary ================\n'
if [ "${#FAILED[@]}" -eq 0 ]; then
  # Only a fully green run writes the marker the pre-push hook requires, and
  # it names the exact commit the tag must point at.
  printf 'sha=%s\nepoch=%s\n' "$RELEASE_SHA" "$(date +%s)" \
    > "$ROOT/.git/bialet-release-gate"
  echo "All local CI jobs passed for $RELEASE_SHA."
  echo "Marker written: .git/bialet-release-gate"
  exit 0
fi
printf 'Failed jobs:\n'
for f in "${FAILED[@]}"; do printf '  - %s\n' "$f"; done
exit 1
