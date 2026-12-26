#!/usr/bin/env bash
# Build the static Windows PE and run the full suite under Wine.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

cd "$ROOT_DIR"
./tools/release/build-windows.sh
apt_install wine64 lsof

$SUDO sh -c 'mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true'
if ! $SUDO test -e /proc/sys/fs/binfmt_misc/WinePE; then
  $SUDO sh -c 'echo ":WinePE:M::MZ::/usr/bin/wine64:" > /proc/sys/fs/binfmt_misc/register'
fi
# First wine call initialises the prefix; on an emulated or cold runner it can
# outlast the suite's server startup wait, so create it up front.
WINEDEBUG=-all wineboot -u >/dev/null 2>&1 || true
WINEDEBUG=-all ./tests/run.sh ./build/bialet.exe
