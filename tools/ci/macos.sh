#!/usr/bin/env bash
# macOS arm64 job: build the release binary and run the suite.
#
# BIALET_SKIP_CRON_RELOAD_TEST: GitHub's hosted macOS runners have been
# observed to drop the cron file's FSEvents notification outright (not just
# delay it) -- see tests/run.sh for the full explanation. It is set by default
# here so the local gate runs the same check the CI job does.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

cd "$ROOT_DIR"
./tools/release/build-macos.sh
BIALET_SKIP_CRON_RELOAD_TEST="${BIALET_SKIP_CRON_RELOAD_TEST:-1}" make check
