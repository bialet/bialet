#!/usr/bin/env bash
# Build the Docker image from the Dockerfile; release.yml pushes the same
# build. linux/amd64 keeps the local Apple Silicon build identical to the CI
# and release image.
set -euo pipefail
source "$(dirname "$0")/../ci/lib.sh"

cd "$ROOT_DIR"
docker build --platform linux/amd64 -t bialet-ci:check .
