#!/usr/bin/env bash
# Shared helpers for the job scripts in tools/ci and tools/release.
#
# The same scripts run in GitHub Actions and from tools/check_release.sh, so
# there is one definition of every job instead of two that drift. Sourced by
# the scripts; not meant to be executed directly.
set -euo pipefail

if [ -z "${ROOT_DIR:-}" ]; then
  _script_dir="$(cd "$(dirname "${BASH_SOURCE[1]:-$0}")" && pwd)"
  ROOT_DIR="$(cd "$_script_dir/../.." && pwd)"
fi

if [ -z "${SUDO+x}" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
  else
    SUDO="sudo"
  fi
fi

export DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-noninteractive}"
export TZ="${TZ:-UTC}"

CACHE_DIR="${BIALET_CI_CACHE:-$HOME/.cache/bialet-ci}"
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)}"

apt_install() {
  $SUDO apt-get update -qq
  $SUDO apt-get install -y -qq ca-certificates "$@" >/dev/null
}

verify_sha256() {
  local file="$1" digest="$2"
  if command -v sha256sum >/dev/null 2>&1; then
    echo "$digest  $file" | sha256sum -c - >/dev/null
  else
    echo "$digest  $file" | shasum -a 256 -c - >/dev/null
  fi
}

# download_file URL DEST SHA256
# Reuses a cached copy when its digest matches, otherwise downloads atomically
# and verifies the digest before moving it into place.
download_file() {
  local url="$1" dest="$2" digest="$3"
  mkdir -p "$(dirname "$dest")"
  if [ -f "$dest" ] && verify_sha256 "$dest" "$digest"; then
    return 0
  fi
  local tmp="${dest}.$$.tmp"
  rm -f "$tmp"
  curl -fsSL -o "$tmp" "$url"
  verify_sha256 "$tmp" "$digest"
  mv -f "$tmp" "$dest"
}
