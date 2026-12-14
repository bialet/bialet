# Contributing to Bialet

Thanks for your interest in contributing. Bialet is a single-binary web
framework written in C that embeds a modified Wren VM and SQLite. This
guide covers how to set up, build, test, and submit changes.

## Code of Conduct

Be respectful. Keep discussions constructive. Assume good intent. The full
expectations, including what is not acceptable and how a report is handled, are
in [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

## Getting Started

### Prerequisites

- A C17-compatible compiler (`gcc` or `clang`) and `make`
- `git`
- Development headers for SQLite, libcurl, and OpenSSL (see below)
- `python3`: `make check` uses it for the embedded-source check
  (`check-wren-inc`) and for the docs style gate. It is also what regenerates
  the embedded Wren sources (`make wren_files`)

**Linux:**

Package names vary by distribution, but the set is always the same: a C17
compiler (`gcc`/`clang`), `make`, and development headers for SQLite, libcurl,
and OpenSSL. OpenSSL is optional but recommended (enables TLS); the build
auto-detects it and links it in when present.

**Debian / Ubuntu / Linux Mint / Pop!\_OS / Kali (apt):**

```bash
sudo apt install -y build-essential libsqlite3-dev libcurl4-openssl-dev libssl-dev
```

**Fedora / RHEL / CentOS Stream / Rocky Linux / AlmaLinux (dnf):**

```bash
sudo dnf install -y gcc make sqlite-devel libcurl-devel openssl-devel
```

**Arch Linux / Manjaro / EndeavourOS (pacman):**

```bash
sudo pacman -S --needed base-devel sqlite curl openssl
```

`base-devel` provides the compiler and `make`; the SQLite and libcurl dev
headers ship inside the regular `sqlite` and `curl` packages.

**openSUSE (zypper):**

```bash
sudo zypper install -y gcc make sqlite3-devel libcurl-devel libopenssl-devel
```

**Alpine Linux (apk):**

```bash
sudo apk add build-base sqlite-dev curl-dev openssl-dev
```

**Void Linux (xbps):**

```bash
sudo xbps-install -y base-devel sqlite-devel libcurl-devel openssl-devel
```

**NixOS (nix):**

```bash
nix-shell -p gcc sqlite curl openssl
```

**Gentoo (emerge):**

`gcc` and `make` are part of the base toolchain on Gentoo and usually already
installed. Add the libraries:

```bash
sudo emerge --ask dev-db/sqlite net-misc/curl dev-libs/openssl
```

**macOS:**

```bash
brew install sqlite3 curl openssl pkg-config
```

**Windows**: Bialet is cross-compiled from Linux with MinGW (see
[Cross-compiling](#cross-compiling) below). The resulting binary needs these
DLLs alongside it at runtime:

- `libsqlite3-0.dll`
- `libcrypto-3-x64.dll`
- `libssl-3-x64.dll`

OpenSSL is optional but recommended for production (enables TLS). The build
auto-detects it and defines `HAVE_SSL` when present; on macOS it is located
via `pkg-config`.

### Build

```bash
git clone https://github.com/bialet/bialet.git
cd bialet
make               # compiles to ./build/bialet
make install       # copies the binary to ~/.local/bin
```

The default build uses `-Wall -Wextra -Werror` and links against
`libsqlite3`, `libcurl`, `libpthread`, and `libm` (plus `libssl`/`libcrypto`
when OpenSSL is detected).

`make MIMALLOC=1` links mimalloc as the allocator instead. A plain `make`
never needs it and nothing is vendored; the official Linux release binaries
and the Debian/Ubuntu package enable it for you. See the README for the
measured effect.

#### Make targets

| Target                     | Description                                                          |
| -------------------------- | -------------------------------------------------------------------- |
| `make` / `make all`        | Build the binary to `./build/bialet`                                 |
| `make install`             | Copy the binary to `~/.local/bin`                                    |
| `make uninstall`           | Remove the installed binary                                          |
| `make check`               | Build, run the tests, the docs examples, and the docs style gate     |
| `make installcheck`        | Install, then run the tests against the installed binary             |
| `make static`              | Linux only: statically linked, self-contained binary                 |
| `make static-musl`         | musl target: SQLite, curl, and OpenSSL linked in                     |
| `make MIMALLOC=1`          | Link mimalloc as the allocator (needs the mimalloc library)          |
| `make wren_files`          | Regenerate `src/*.wren.inc` from `src/*.wren`                        |
| `make check-wren-inc`      | Verify every committed `.inc` matches a fresh regeneration           |
| `make check-examples`      | Run the documentation example apps against the binary                |
| `make check-mingw`         | MinGW syntax gate for Windows (skips without the toolchain)          |
| `make check-docs-style`    | Enforce `docs/STYLE.md`: dashes, filler, 20-word sentences           |
| `make coverage`            | Per-file line coverage of the C sources (see `tools/coverage.sh`)    |
| `make install-hooks`       | Point `core.hooksPath` at `.githooks`                                |
| `make html`                | Build the documentation with Sphinx                                  |
| `make check-release-links` | Check the built site's release links resolve (needs network)         |
| `make clean`               | Remove `build/` and test databases                                   |

### Cross-compiling

Docker-based, one-shot (no local MinGW setup needed):

```bash
./tools/crosscompile.sh windows   # or: linux | all
```

This cross-builds static SQLite and OpenSSL for the `x86_64-w64-mingw32`
target inside a container, then runs `CC=x86_64-w64-mingw32-gcc make
static`. The resulting binary is copied to `build/bialet-windows-x86_64.exe`.

If you already have a MinGW cross-toolchain and SQLite/OpenSSL built for
`x86_64-w64-mingw32` on your machine, you can skip Docker:

```bash
CC=x86_64-w64-mingw32-gcc make static
```

See `tools/crosscompile.sh`'s `build_windows()` function for the exact
dependency-build steps if you need to set these up manually.
`.github/workflows/release.yml` runs the same process for releases.

### Run Tests

```bash
# Full test suite (integration + built-in tests)
make check

# Integration tests only
./tests/run.sh ./build/bialet 127.0.0.1 7111

# Built-in test framework only
./build/bialet -T tests/
```

By default, both suites print a colored line per test (✓ passed, ✗ failed,
○ skipped) plus a summary. Pass `-q` for quiet/CI-friendly output instead: no
colors, no per-test lines, just one summary line and a `### FAIL` block per
failure:

```bash
./tests/run.sh -q ./build/bialet 127.0.0.1 7111
./build/bialet -T tests/ -q
```

```
$ ./build/bialet -T tests/ -q
1 of 14 tests failed in 110ms

### FAIL _tests/login.wren:37 - login
Expected code to be 401 but was 500
```

### Testing Against a Remote Server

`tests/run.sh` can run the integration suite against a bialet instance
running elsewhere. That is useful for validating a cross-compiled binary, such
as the Windows `.exe`, without running it locally. Pass `-` as the executable
to skip spawning a local process:

```bash
./tests/run.sh - <remote-host> <port> <echo-port>
```

To set this up:

1. Copy the binary and the `tests/` directory to the target machine.
2. On that machine, start two instances the way `run.sh` would locally: one
   serving `tests/` on the main port, one serving `tests/echo` on the echo
   port.
3. From your dev machine, run the command above pointing at that host.

Three things are skipped in this mode. Syntax validation (`-t`) and dev-mode
tests both need local binary access. The symlink and filesystem-sharing
regression test runs only when the remote server sees the same filesystem as the
test runner.

### Run in Development Mode

Run the freshly built binary against an app directory. The `dev` argument turns
on live reload, the in-browser error page, and auto-open:

```bash
./build/bialet dev /path/to/dev-app
```

Without `dev` the same server runs with reload and error display off. There is
no `make dev` target; the binary is the entry point.

If you changed any embedded `.wren` source under `src/`, regenerate the C
string includes before rebuilding:

```bash
make wren_files && make
```

### Core Dumps

Core dumps are disabled at startup. Bialet holds the `--secret-key-file`
deployment key in memory for the whole life of the process, so a dump written
after a `SIGSEGV`, `SIGABRT`, or `SIGQUIT` contains that key in cleartext, and
the default `core_pattern` puts the file in the working directory, where the
static handler serves any name that does not start with `_` or `.`. `main()`
sets `RLIMIT_CORE` to 0 before the fork loop, so the supervisor and every HTTP
child inherit it.

When you need a dump to debug a crash, rebuild with dumps enabled:

```bash
make -B EXTRA_CFLAGS=-DBIALET_ALLOW_CORE_DUMPS=1
# or set BIALET_ALLOW_CORE_DUMPS to 1 in src/bialet.h
```

`-B` matters: the Makefile does not track `CFLAGS` changes, so a plain `make`
on an up-to-date tree keeps the objects built without the flag and the binary
silently stays dump-free.

Rebuild without the flag before running `make check` or committing. If the
environment forbids `setrlimit` (some sandboxes), startup prints a
`setrlimit(RLIMIT_CORE)` warning and continues. The limit is not applied
there.

On Windows the macro has no effect: `RLIMIT_CORE` does not exist, and dumps
are controlled by Windows Error Reporting.

## Project Structure

```
src/       : C runtime, Wren VM, HTTP server, SQLite bindings
docs/      : User-facing documentation (Sphinx + MyST)
tests/     : Integration tests (shell runner + .wren test files)
tools/     : Build helpers (wren_to_c_string.c, cross-compile)
```

Key C entrypoints:
- `src/main.c`: process lifecycle, reload, cron, migrations
- `src/server.c`: HTTP dispatch, path resolution

[docs/internals.md](docs/internals.md) explains how the pieces fit: the
supervisor and worker processes, the Wren VM lifecycle, the request path, and
the invariants a change must not break.

## Development Workflow

1. Fork the repository and create a feature branch
2. Enable the pre-commit hook: `make install-hooks`
3. Make your changes following the naming and style guidelines below
4. Add tests if applicable
5. Run `make` and `make check` to validate
6. Submit a pull request

The pre-commit hook (`.githooks/pre-commit`) validates clang-format on staged
C/H files and runs `make check` on every commit. Skip it selectively with
`SKIP_CLANG_FORMAT=1` and/or `SKIP_BIALET_TESTS=1`.

### Versioning and deprecation

Bialet follows semantic versioning for the public surface: the Wren API in
`src/bialet.wren` and `src/wren_core.wren`, the CLI flags, the HTTP behaviour,
and the app file layout.

- A patch release fixes behaviour without requiring an app change.
- A minor release adds API, flags or features; existing apps keep working.
- A major release may remove or change any of them.

Only the latest release receives security fixes. When something has to go, it
is deprecated in a minor release first: the release notes name the replacement,
the old spelling keeps working with a note, and removal happens no earlier than
the next major. `CHANGELOG.md` history is not rewritten, so a version that
never shipped is not listed as if it had.

## Code Style

### C Code

Bialet enforces two standards on C code: **naming conventions** and
**clang-format** (the `.clang-format` file in the repo root). Both are checked
automatically by the pre-commit hook.

#### Naming Conventions

All user-defined identifiers follow snake_case. This applies to functions,
global variables, and static globals. It does not apply to:

- Standard C library and POSIX functions (`printf`, `fopen`, `pthread_create`)
- Macros (`#define`) and enum constants (these are `UPPER_CASE`)
- Strings, comments, and Wren-side identifiers
- Vendored third-party code (`wren_*`, `dmon.h`, `getopt.c`, `getopt.h`,
  `favicon.h`)

**Function names:**

- snake_case (lowercase with underscores); CamelCase is prohibited
- Verb-first ordering (action then object): `install_cron()`,
  `trigger_reload_files()`, `start_server()`, `create_bialet_query()`
- Module-prefix names are fine and stay put: `livereload_init()`,
  `bialet_run()`, `server_poll()`

**Variables:**

- Global and static-global variables are snake_case
- Struct/typedef names keep their existing style (e.g. `BialetConfig`); do not
  rename them
- Local variables keep their current names unless clearly poorly named

When you rename a function, update every definition, declaration in `src/*.h`,
and callsite in the same commit. The pre-commit hook enforces this
consistently.

#### clang-format

- Run `clang-format -i --style=file <files>` on every file you touch before
  committing
- Formatting follows `.clang-format` (LLVM-based, 2-space indent, 85-char
  column limit, `PointerAlignment: Left`, `SpaceBeforeParens: Never`)
- The pre-commit hook validates staged C/H files with
  `clang-format --dry-run --Werror` and rejects unformatted commits
- Vendored files are excluded from validation: `wren_*`, `dmon.h`, `getopt.c`,
  `getopt.h`, `favicon.h`

#### Other C Rules

- Use `size_t` for lengths, not `int`
- Prefer `snprintf` over `sprintf`
- Check every `malloc`, `realloc`, `calloc`, and `strdup` for NULL
- Never pass user-controlled strings as format arguments
- Preserve public APIs in `src/*.h`
- Avoid reordering exported structs without adjusting consumers

See `AGENTS.md` for a full list of C security rules.

### Wren Code

- Follow existing patterns in `docs/examples/` and `tests/`
- Use the built-in Test class for test files
- Keep modules focused and single-purpose

### Documentation

- Sphinx with the MyST (Markdown) parser
- `docs/requirements.txt` holds the direct pins. `docs/requirements.lock` is the
  hash-pinned lockfile that CI installs, so build with that file
- Prose rules are in [docs/STYLE.md](docs/STYLE.md), and
  `make check-docs-style` enforces the mechanical ones

```bash
python3 -m pip install --require-hashes -r docs/requirements.lock
# Pygments ships no Wren lexer; install the one in the repo
cp docs/lexer.py "$(python3 -c 'import os, pygments; print(os.path.dirname(pygments.__file__))')/lexers/wren.py"
make html
```

## CI/CD

Five GitHub Actions workflows:
- **ci.yml** (CI): on every pull request and every push to `main`: builds with
  gcc 11, gcc 13, and clang, then runs `make check`; compiles every source for
  `_WIN32` with MinGW (`Windows syntax (MinGW)`); compiles the tree against musl
  in the Alpine image the release ships (`Linux musl (Alpine)`); and runs the
  suite on `ubuntu-22.04-arm` (`Test (gcc, ubuntu-22.04-arm)`). Those last three
  cover the artifacts `make check` never builds, which used to fail only after
  the tag. `Sanitizers (ASan + UBSan)` builds with both sanitizers and fails on
  any report. All eight jobs are required status checks on `main`: `Lockfile /
  Verify actions.lock`, the three `Test` legs, `Sanitizers (ASan + UBSan)`,
  `Windows syntax (MinGW)`, `Linux musl (Alpine)` and
  `Test (gcc, ubuntu-22.04-arm)`. Renaming a job drops
  the requirement silently, so update the branch protection rule in the same
  change
- **release.yml**: on version tags (`v*`): a guard job first refuses a tag that
  is not on `main` or whose version does not match `BIALET_VERSION`; then it
  builds platform binaries (Linux x86_64, Linux x86_64 static musl, Linux
  ARM64, macOS ARM64, Windows),
  creates the GitHub Release with the archives and `SHA256SUMS`, bumps the
  Homebrew formula, publishes the Debian source package to the PPA, and finally
  redeploys the documentation, so the site's download links go live only once
  the assets exist. The image and release jobs use the `release` environment;
  add required reviewers there to hold a publish
- **sphinx.yml** (Documentation): builds `docs/` and deploys it to
  `bialet.dev`. It is deliberately not triggered by a push: the site embeds
  download links for one tag, so it is called by `release.yml` after the
  release, and run by hand after a docs change (Actions → Documentation → Run
  workflow; tick `verify_links` to fail on a download link that does not
  resolve)
- **ppa.yml** (PPA): builds and signs the Debian source package; called by
  `release.yml`, and run by hand to (re)publish a specific tag
- **lockfile.yml** (Lockfile): verifies `.github/workflows/actions.lock`
  against the workflows and upstream. Run `gh actions-lock` and commit the
  lockfile after adding or changing an action

### Before a Release

A tag is public the moment it is pushed, so every shipped platform is built and
tested before the tag, not after:

- macOS arm64, on the host: `make clean && make && make check && make check-mingw`
- Linux x86_64, in `ubuntu:24.04` with the release flags:

  ```bash
  docker run --rm -v "$PWD:/src:ro" ubuntu:24.04 bash -c '
    apt-get update -qq && apt-get install -y -qq build-essential libsqlite3-dev \
      libcurl4-openssl-dev libssl-dev python3 curl sqlite3 >/dev/null
    mkdir /w && cp -a /src/. /w && cd /w && make clean && make -j4 &&
    ./tests/run.sh ./build/bialet && ./build/bialet -T tests'
  ```

  `make clean` inside the copy matters. The copy brings the host's `build/`
  directory, and macOS objects do not link on Linux.
- Windows x86_64: `make check-mingw` for the syntax gate. The Wine suite needs
  an x86_64 Linux host; on Apple Silicon a container runs `aarch64` and cannot
  load the PE.

A platform that cannot be checked locally blocks the release. clang on macOS
does not diagnose GCC-only warnings such as `-Wformat-truncation`, and the
release sets `-Werror`. A macOS-only gate has already shipped a tag that no
platform could build.

Do not mix build directories either. The Windows cross-compile leaves PE
objects in `build/`, and a later host build fails on them. Run `make clean`
after a cross build.

## Submitting Changes

1. Ensure your branch is based on `main`
2. Keep PRs small and focused: one change per PR
3. Write a clear description of what changed and why
4. Link any related issues
5. CI must pass before merge

`main` is protected: the `CI` checks are required, and force-pushes and branch
deletion are blocked. A maintainer can still push directly for a trivial fix,
but anything touching C, the Wren bindings, or a test should go through a pull
request so the checks run on it.

The repository's expectations for behavior are in
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

## Reporting Issues

- Search [existing issues](https://github.com/bialet/bialet/issues) first
- Include steps to reproduce, expected behavior, and actual behavior
- Include your OS and Bialet version (`bialet` with no args shows version)
- The issue templates ask for these; a bug report without a reproduction gets
  closed with a request for one

Security problems never go in a public issue. See
[SECURITY.md](SECURITY.md) for private reporting and for what is in scope.

## Questions?

Open a [GitHub Discussion](https://github.com/bialet/bialet/discussions). Blank
issues are disabled, so "how do I" questions land there instead of in the
tracker.
