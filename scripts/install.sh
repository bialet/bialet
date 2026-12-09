#!/bin/sh
# Bialet installer — curl -fsSL https://get.bialet.dev | sh
set -e

# ── Configuration ──────────────────────────────────────────────
BIN_NAME="bialet"
REPO="bialet/bialet"
INSTALL_DIR="${BIN_DIR:-$HOME/.local/bin}"

# ── Helpers ────────────────────────────────────────────────────
bold()   { printf "\033[1m%s\033[0m\n" "$*"; }
green()  { printf "\033[32m%s\033[0m\n" "$*"; }
yellow() { printf "\033[33m%s\033[0m\n" "$*"; }
red()    { printf "\033[31m%s\033[0m\n" "$*" >&2; }
abort()  { red "$1"; exit 1; }

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# ── Detect platform ────────────────────────────────────────────
OS="$(uname -s)"
ARCH="$(uname -m)"

case "$OS" in
  Linux)  PLATFORM="linux" ;;
  Darwin) PLATFORM="macos" ;;
  *)       abort "Unsupported OS: $OS" ;;
esac

case "$ARCH" in
  x86_64|amd64)  ARCH_NORM="x86_64" ;;
  aarch64|arm64) ARCH_NORM="arm64" ;;
  i386|i486|i586|i686) ARCH_NORM="386" ;;
  *)              abort "Unsupported architecture: $ARCH" ;;
esac

# ── Detect the C library ───────────────────────────────────────
# The glibc archives ask the loader for /lib64/ld-linux-*.so.2 and depend on
# fifteen shared libraries, so they cannot run on a musl system at all (Alpine,
# postmarketOS, Void-musl): the installed binary dies on the missing
# interpreter. Those platforms get a separate fully static archive, published
# with a `-musl` suffix.
LIBC="glibc"
if [ "$PLATFORM" = "linux" ]; then
  if ldd --version 2>&1 | grep -qi musl \
     || ls /lib/ld-musl-*.so.1 >/dev/null 2>&1; then
    LIBC="musl"
  fi
fi

# Only x86_64 is published for musl. Say so before downloading glibc bytes that
# install cleanly and then fail to start.
if [ "$LIBC" = "musl" ] && [ "$ARCH_NORM" != "x86_64" ]; then
  abort "No musl build is published for $ARCH_NORM (only linux-x86_64-musl).\
 Build from source: git clone https://github.com/$REPO && cd bialet && make"
fi

# ── Detect package manager ─────────────────────────────────────
detect_package_manager() {
  if [ "$(uname -s)" = "Darwin" ]; then
    command -v brew >/dev/null 2>&1 && echo "brew" || echo "macos-nobrew"
    return
  fi
  for _pm in dnf apt-get apk pacman zypper yum; do
    if command -v "$_pm" >/dev/null 2>&1; then
      echo "$_pm"
      return
    fi
  done
  echo "unknown"
}

pm="$(detect_package_manager)"

sudo_cmd=""
case "$pm" in
  macos-nobrew|unknown) ;;
  brew) ;;
  *) command -v sudo >/dev/null 2>&1 && sudo_cmd="sudo" ;;
esac

# ── Installer dependencies (needed by this script) ──────────────
missing=""
for cmd in curl tar mktemp; do
  command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
done
missing="${missing# }"

if [ -n "$missing" ]; then
  yellow "==> Installing installer dependencies: $missing"
  case "$pm" in
    dnf)
      $sudo_cmd dnf install -y $missing
      ;;
    yum)
      $sudo_cmd yum install -y $missing
      ;;
    apt-get)
      $sudo_cmd apt-get update -qq
      DEBIAN_FRONTEND=noninteractive $sudo_cmd apt-get install -y -q $missing
      ;;
    apk)
      $sudo_cmd apk add --no-cache $missing
      ;;
    pacman)
      $sudo_cmd pacman -Sy --noconfirm $missing
      ;;
    zypper)
      $sudo_cmd zypper -n install $missing
      ;;
    brew)
      brew install $missing
      ;;
    macos-nobrew)
      echo "Error: missing $missing on macOS without Homebrew." >&2
      echo "Install Homebrew from https://brew.sh and re-run, or install the packages manually." >&2
      exit 1
      ;;
    unknown|*)
      echo "Error: could not detect a supported package manager." >&2
      echo "Detected: OS=$(uname -s), Arch=$(uname -m)" >&2
      echo "Install $missing manually and re-run." >&2
      exit 1
      ;;
  esac
fi

# ── App runtime dependencies (macOS only; Linux binary is static) ─
if [ "$OS" = "Darwin" ]; then
  case "$pm" in
    brew)
      brew install sqlite3 curl openssl 2>/dev/null || true
      ;;
    macos-nobrew)
      yellow "==> Warning: cannot install app dependencies without Homebrew."
      yellow "    Install sqlite3, openssl, and curl manually."
      ;;
  esac
fi

# ── Fetch latest release tag ───────────────────────────────────
# BIALET_VERSION=vX.Y.Z installs a specific release and skips the API call.
TAG="${BIALET_VERSION:-}"
if [ -z "$TAG" ]; then
  echo "==> Fetching latest Bialet release..."
  RELEASE_URL="https://api.github.com/repos/$REPO/releases/latest"
  TAG=$(curl -fsSLf "$RELEASE_URL" 2>/dev/null | grep '"tag_name"' | head -1 | sed 's/.*"tag_name": *"\([^"]*\)".*/\1/')
fi

if [ -z "$TAG" ]; then
  abort "Could not determine the latest release (GitHub API unreachable or rate-limited). Set BIALET_VERSION=vX.Y.Z to install a specific release."
fi

case "$TAG" in
  v*) ;;
  *) TAG="v$TAG" ;;
esac
green "==> Latest version: ${TAG#v}"

# ── Download ───────────────────────────────────────────────────
# The musl archive only exists for x86_64, so the suffix stays empty elsewhere.
ASSET_SUFFIX=""
[ "$LIBC" = "musl" ] && ASSET_SUFFIX="-musl"

TARNAME="${BIN_NAME}-${TAG}-${PLATFORM}-${ARCH_NORM}${ASSET_SUFFIX}.tar.gz"
DOWNLOAD_URL="https://github.com/$REPO/releases/download/$TAG/$TARNAME"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "==> Downloading $TARNAME..."
curl -fsSLf "$DOWNLOAD_URL" -o "$TMPDIR/$TARNAME" || abort "Download failed. Check that release $TAG publishes $TARNAME."

# ── Verify checksum ────────────────────────────────────────────
# Releases from 1.2.12 publish SHA256SUMS next to the archives. A missing
# checksum is fatal: the download and the checksum come from the same release,
# so verifying only catches corruption, but an unchecked archive catches
# nothing at all.
CHECKSUMS_URL="${DOWNLOAD_URL%/*}/SHA256SUMS"
if ! curl -fsSL "$CHECKSUMS_URL" -o "$TMPDIR/SHA256SUMS" 2>/dev/null; then
  abort "No SHA256SUMS published for $TAG. Refusing to install an unverified archive."
fi
EXPECTED=$(awk -v f="$TARNAME" '$2 == f { print $1; exit }' "$TMPDIR/SHA256SUMS")
if [ -z "$EXPECTED" ]; then
  abort "$TARNAME is not listed in SHA256SUMS. Refusing to install an unverified archive."
fi
ACTUAL=$(sha256_of "$TMPDIR/$TARNAME")
if [ "$EXPECTED" != "$ACTUAL" ]; then
  abort "Checksum mismatch for $TARNAME. Expected $EXPECTED, got $ACTUAL."
fi
green "==> Checksum verified."

# ── Verify build provenance ────────────────────────────────────
# Newer releases attest the archives with the release workflow's OIDC
# identity. `gh attestation verify` checks that signature against the
# repository, so a checksum file rewritten beside the archive does not pass.
# Releases older than the attestation step have no entry; they still install
# on the checksum. Set BIALET_REQUIRE_ATTESTATION=1 to make that fatal.
if command -v gh >/dev/null 2>&1; then
  if gh attestation verify "$TMPDIR/$TARNAME" --repo "$REPO" \
      --signer-workflow "$REPO/.github/workflows/release.yml" >/dev/null 2>&1; then
    green "==> Build provenance verified."
  elif [ "${BIALET_REQUIRE_ATTESTATION:-0}" = "1" ]; then
    abort "Build provenance verification failed for $TARNAME (BIALET_REQUIRE_ATTESTATION=1)."
  else
    yellow "==> Warning: no verified build provenance for $TAG (it may predate attestations)."
  fi
elif [ "${BIALET_REQUIRE_ATTESTATION:-0}" = "1" ]; then
  abort "BIALET_REQUIRE_ATTESTATION=1 but gh is not installed, so provenance cannot be verified."
else
  yellow "==> Warning: gh not found; build provenance not checked (checksum verified)."
fi

# ── Verify tar ──────────────────────────────────────────────────
if ! tar tzf "$TMPDIR/$TARNAME" > /dev/null 2>&1; then
  abort "Downloaded file is not a valid tar.gz. Release asset may be missing for $TAG."
fi

# ── Install ────────────────────────────────────────────────────
echo "==> Installing to $INSTALL_DIR..."
mkdir -p "$INSTALL_DIR"

tar xzf "$TMPDIR/$TARNAME" -C "$TMPDIR"
BIN_PATH=$(find "$TMPDIR" -name "$BIN_NAME" -type f | head -1)
if [ -z "$BIN_PATH" ]; then
  abort "Extraction failed: binary not found in archive."
fi
# Write a sibling and rename it into place. On macOS, overwriting a signed
# binary in place leaves the code-signature cache pointing at the old inode;
# the next exec of the new file is killed with SIGKILL even though the same
# bytes run fine under another name. The Makefile install target uses the same
# atomic swap for the same reason.
STAGED="$INSTALL_DIR/.$BIN_NAME.$$"
trap 'rm -rf "$TMPDIR"; rm -f "$STAGED"' EXIT
cp "$BIN_PATH" "$STAGED"
chmod 755 "$STAGED"
mv -f "$STAGED" "$INSTALL_DIR/$BIN_NAME"

# ── PATH hint ──────────────────────────────────────────────────
case ":$PATH:" in
  *:"$INSTALL_DIR":*) ;;  # already in PATH
  *)
    SHELL_RC=""
    case "$SHELL" in
      */zsh)  SHELL_RC="$HOME/.zshrc" ;;
      */bash) SHELL_RC="$HOME/.bashrc" ;;
      */fish) SHELL_RC="$HOME/.config/fish/config.fish" ;;
    esac
    if [ -n "$SHELL_RC" ]; then
      yellow "==> Adding $INSTALL_DIR to PATH in $SHELL_RC"
      echo "export PATH=\"\$PATH:$INSTALL_DIR\"" >> "$SHELL_RC"
      yellow "    Run 'source $SHELL_RC' or restart your shell to use bialet."
    else
      yellow "==> Add $INSTALL_DIR to your PATH to use bialet."
      yellow "    export PATH=\"\$PATH:$INSTALL_DIR\""
    fi
    ;;
esac

# ── Verify ─────────────────────────────────────────────────────
"$INSTALL_DIR/$BIN_NAME" -v || abort "Installation verification failed."

green "==> 🚲 Bialet ${TAG#v} installed successfully!"
