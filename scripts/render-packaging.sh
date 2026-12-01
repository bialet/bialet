#!/bin/sh
# Render the package-manager templates in packaging/ for one release.
#
#   scripts/render-packaging.sh <version> <sha256> <dest>
#
# <version> is the tag without its leading v (1.2.30) and <sha256> is the digest
# of bialet-v<version>-windows-x86_64.zip, the one published in SHA256SUMS. The
# output directory gets the exact tree each tool expects:
#
#   winget/      three manifests for `wingetcreate submit`
#   chocolatey/  a nuspec and its tools/ script for `choco pack`
#   scoop/       bucket/bialet.json for the bucket repository
#
# Both values are checked before they reach a manifest: they end up in URLs and
# in a hash, and sed would happily interpolate a newline or a quote.
set -eu

if [ $# -ne 3 ]; then
  echo "usage: $0 <version> <sha256> <dest>" >&2
  exit 2
fi

VERSION=$1
SHA256=$2
DEST=$3
SRC=$(cd "$(dirname "$0")/.." && pwd)/packaging

case "$VERSION" in
  '' | *[!0-9A-Za-z.-]*)
    echo "render-packaging: unexpected version: $VERSION" >&2
    exit 1
    ;;
esac
if ! printf '%s' "$SHA256" | grep -Eq '^[0-9a-f]{64}$'; then
  echo "render-packaging: unexpected sha256: $SHA256" >&2
  exit 1
fi

for f in \
  winget/Bialet.Bialet.yaml \
  winget/Bialet.Bialet.installer.yaml \
  winget/Bialet.Bialet.locale.en-US.yaml \
  chocolatey/bialet.nuspec \
  chocolatey/tools/chocolateyinstall.ps1 \
  scoop/bucket/bialet.json
do
  mkdir -p "$DEST/$(dirname "$f")"
  sed -e "s|__VERSION__|$VERSION|g" -e "s|__SHA256__|$SHA256|g" \
    "$SRC/$f" > "$DEST/$f"
done

# A template that lost a placeholder would ship a manifest with a literal
# __VERSION__ in it, which the registries reject long after the release is out.
if grep -rn '__[A-Z]*__' "$DEST" > /dev/null 2>&1; then
  echo "render-packaging: unsubstituted placeholder left in the output:" >&2
  grep -rn '__[A-Z]*__' "$DEST" >&2
  exit 1
fi

echo "rendered $VERSION into $DEST"
