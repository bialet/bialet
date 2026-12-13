# Installation

For how to run and configure the `bialet` binary, see
[Command Line Usage](usage.md).

## Install Script

The easiest way to install Bialet on supported platforms (macOS ARM, Ubuntu
x86_64, Ubuntu ARM, Alpine x86_64) is with the install script:

```bash
curl -fsSL https://get.bialet.dev | sh
```

On a musl system the script downloads the static `-musl` archive instead of the
glibc one, which cannot start there (see [Releases](#releases)).

## Docker

Run the published [`bialet/bialet`](https://hub.docker.com/r/bialet/bialet)
image directly with [Docker](https://docs.docker.com/):

```bash
docker run -t -p 127.0.0.1:7001:7001 --user "$(id -u):$(id -g)" \
  -v "$PWD":/var/www bialet/bialet
```

The `-t` flag allocates a pseudo-TTY so the server's logs are colored. Drop it
if you want plain, uncolored output.

The image serves the current directory, which is mounted at `/var/www`.

### Customizing the Application Directory

To serve a different directory, mount it at `/var/www`:

```bash
docker run -t -p 127.0.0.1:7001:7001 --user "$(id -u):$(id -g)" \
  -v /path/to/app:/var/www bialet/bialet
```

### Changing the Default Port

The application listens on port `7001` inside the container. To expose a
different host port, use `-p`:

```bash
docker run -t -p 127.0.0.1:8080:7001 --user "$(id -u):$(id -g)" \
  -v "$PWD":/var/www bialet/bialet
```

## Debian and Ubuntu

Bialet is available as a Debian package from the
[`ppa:bialet/bialet`](https://launchpad.net/~bialet/+archive/ubuntu/bialet)
Personal Package Archive. It is built for every Ubuntu release still in standard
support, on `amd64` and `arm64`:

```bash
sudo add-apt-repository ppa:bialet/bialet
sudo apt update
sudo apt install bialet
```

Upgrades arrive with the rest of your system packages:

```bash
sudo apt update && sudo apt upgrade
```

The package installs the binary as `/usr/bin/bialet` and links against the
distribution's SQLite, libcurl, and OpenSSL. It is not installed as a service:
run `bialet` from your app directory, or point a reverse proxy at it as
described in [Deployment](deployment.md).

> If you previously installed Bialet with the install script, remove
> `~/.local/bin/bialet` first. That path usually comes before `/usr/bin` in
> `PATH`, so the old binary would keep running after the package is installed.

## Brew

Use [Homebrew](https://brew.sh/) to install Bialet on macOS or Linux:

```bash
brew install bialet/bialet/bialet
```

## Windows

### WinGet

```powershell
winget install Bialet.Bialet
```

### Scoop

```powershell
scoop bucket add bialet https://github.com/bialet/scoop-bialet
scoop install bialet
```

WinGet and Scoop install per user, need no Administrator, and put `bialet` on
`PATH`. Each upgrades with its manager's own command (`winget upgrade`,
`scoop update`). Both install the same executable as the zip below.

> ℹ️ A package appears on a registry only after review. WinGet's first
> submission opens a pull request in `microsoft/winget-pkgs` (a few days,
> typically), and later versions go through the same validation. Scoop updates
> as soon as the release is published. Until the package is available, install
> the zip below.

> WinGet reviews a new version before it goes live, so a release can take a day
> or two to appear there, and the version it offers may lag behind the latest
> release. The zip is current as soon as the release is published.

### The zip

Download the latest `bialet.exe` (inside the zip) directly:

- **[bialet-{{release_tag}}-windows-x86_64.zip]({{release_windows_url}})**

Extract it, open PowerShell or Windows Terminal in that folder, and run:

```powershell
.\bialet.exe
```

Double-clicking `bialet.exe` in File Explorer also works: it starts in dev mode
(live reload, in-browser error display, and the browser opens automatically).
The terminal is the better default — it shows the logs and leaves dev mode off.

## Releases

Pre-built binaries for all supported platforms are available on the
[releases page](https://github.com/bialet/bialet/releases):

| Platform       | Download                                                                 |
| -------------- | ------------------------------------------------------------------------ |
| macOS ARM64    | [bialet-{{release_tag}}-macos-arm64.tar.gz]({{release_macos_arm64_url}}) |
| Linux x86_64   | [bialet-{{release_tag}}-linux-x86_64.tar.gz]({{release_linux_x64_url}})  |
| Linux x86_64, musl | [bialet-{{release_tag}}-linux-x86_64-musl.tar.gz]({{release_linux_x64_musl_url}}) |
| Linux ARM64    | [bialet-{{release_tag}}-linux-arm64.tar.gz]({{release_linux_arm64_url}}) |
| Windows x86_64 | [bialet-{{release_tag}}-windows-x86_64.zip]({{release_windows_url}})     |

The `-musl` archive is built for Alpine and other musl distributions, and it is
the only one that runs there: the regular Linux archives are linked against
glibc and against fifteen shared libraries, so on a musl system the loader path
in them (`/lib64/ld-linux-x86-64.so.2`) does not exist and the binary never
starts. The musl archive is fully static — no SQLite, libcurl or OpenSSL
package needed on the target. It is published for `x86_64` only; 32-bit x86 and
musl ARM64 have to build from source.

Download the archive for your platform, extract it, and place the binary
(`bialet` on macOS/Linux, `bialet.exe` on Windows) in your `PATH`:

```bash
# macOS / Linux
tar xzf bialet-{{release_tag}}-linux-x86_64.tar.gz
sudo mv bialet /usr/local/bin/
```

Each release publishes a `SHA256SUMS` file next to the archives. To check a
download by hand:

```bash
archive=bialet-{{release_tag}}-linux-x86_64.tar.gz
curl -fsSLO https://github.com/bialet/bialet/releases/download/{{release_tag}}/SHA256SUMS
grep -E "[[:space:]]$archive$" SHA256SUMS > "$archive.sha256"
[ -s "$archive.sha256" ] || { echo "no checksum for $archive" >&2; exit 1; }
sha256sum -c "$archive.sha256"   # shasum -a 256 -c on macOS
```

Do not use `--ignore-missing`: an archive that is absent from `SHA256SUMS`
would then pass the check.

The install script does this automatically: it refuses an archive whose checksum
does not match and also refuses a release that publishes no `SHA256SUMS` at all.
Newer releases also carry a GitHub build-provenance attestation; when `gh` is
installed the script verifies it against the repository, and
`BIALET_REQUIRE_ATTESTATION=1` makes an unverifiable archive fatal.

## Building from Source

```bash
git clone https://github.com/bialet/bialet.git
cd bialet
make
make install
```

On a musl system, build the static binary instead: `make static-musl` links
SQLite, libcurl and OpenSSL in, so the result needs nothing from the target.
Alpine packages the static archives it needs (`sqlite-static`, `curl-static`,
`openssl-libs-static` and the rest, listed in the Makefile).

For per-OS dependencies, cross-compiling (including Windows), the full list of
`make` targets, and the development workflow, see
[CONTRIBUTING.md](https://github.com/bialet/bialet/blob/main/CONTRIBUTING.md) on
GitHub.
