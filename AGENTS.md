# Bialet Development Guide

Bialet is a single-process C web framework embedding a heavily modified Wren
language and SQLite.

## Project Structure

- `src/` - C runtime & Wren glue
- `docs/` - User-facing documentation
- `docs/examples/` - App examples
- `tests/` - Integration tests

## Quick Commands

```bash
# Build
make

# Run tests
./tests/run.sh ./build/bialet 127.0.0.1 7111

# Alternative: make check (calls tests/run.sh, then validates the Wren
# examples on the docs landing page with `bialet -t`)
make check

# Only the documentation examples
make check-examples

# Install (copies build/bialet to ~/.local/bin)
make install

# Enable pre-commit hook (clang-format validation + tests)
make install-hooks

# Clean build
make clean && make
```

## Pre-commit Hook

- `.githooks/pre-commit` runs on every commit: clang-format validation on staged
  C/H files (vendored `wren_*`, `dmon.h`, `getopt.*`, `favicon.h` excluded) and
  the full `make check` suite.
- Enable it with `make install-hooks` (sets `core.hooksPath` to `.githooks`).
- Bypass selectively with `SKIP_CLANG_FORMAT=1` and/or `SKIP_BIALET_TESTS=1`.

## Runtime & Development Notes

### C Entrypoints

- `src/main.c` - Process lifecycle, reloads, cron, migrations
- `src/server.c` - HTTP dispatch, path resolution

### Special Wren Files

Wren app files are plain `.wren` files served from a root app directory:

- `_app.wren` - Site template / app namespace
- `<folder>.wren` - Path-based route handlers (server walks up the URL path
  and probes a `.wren` file named after each segment; deepest match wins),
  used only when SEO friendly URLs is a must. Prefer GET parameters otherwise.
- `_migration.wren` or `/_app/migration.wren` - DB migrations (run at start)
- `/_cron.wren` or `/_app/cron.wren` - Optional cron tasks
- `_db.sqlite3` - SQLite DB file for the app

### Security & Routing

Files starting with `_` or `.` are forbidden (server returns 403). The server
prefers `.wren` handlers, falls back to `.html`, and attempts directory index
files.

## Bialet App Patterns

- Think of Bialet apps as classic multi-page web apps, not single-page apps.
  Server renders full pages; use forms and links for navigation.
- Inline HTML: `{{ ... }}` interpolation inside `<...>` blocks
- Queries: Use backticks `` `SELECT ...` `` for prepared Query objects with `?`
  placeholders
- Request handling: `Request.isPost`, `Request.post(name)`, `return` for response body,
  `Response.redirect(path)`. **IMPORTANT: `Request.post(name)` returns `null` when
  the key is missing — always use `|| ""` or a null check before string operations.**
- DB values come back as strings - convert with `Num.fromString(...)` before
  numeric math or use `query.num` for direct numeric retrieval.

## Build & Link Notes

- `Makefile` uses `-lsqlite3`, `-lcurl`, and conditionally links OpenSSL
- Changes touching networking or DB need matching LDFLAGS/CFLAGS updates
- Wren sources embedded as C strings via `tools/wren_to_c_string.c` and
  `wren_*.wren.inc` files

## Tests & CI

- `tests/run.sh` drives integration checks by calling the built binary and
  asserting HTTP responses
- **Keep the full suite under 2 minutes.** When `Elapsed Time` from
  `tests/run.sh` passes 2 minutes, stop and review the slowest tests before
  adding more. Consolidate overlapping cases, replace fixed sleeps with
  polling, and put timing waits behind short test-only overrides; do not drop
  coverage just to gain time.
- Documentation built with Sphinx (`docs/`); workflow in
  `.github/workflows/sphinx.yml`

### Before a release: every OS, before the tag (blocking gate)

The tag is public the moment it is pushed, and the workflow builds it after.
Every platform the release ships must therefore be built and tested **before**
the tag. This gate is not advisory and has no "state it as a gap" escape: a
platform that cannot be checked locally is a release blocker, not a caveat.
1.4.0 was tagged after a macOS-only gate and Linux x86_64, Linux arm64, Windows
and Docker all failed on `-Wformat-truncation`; the tag is public and has no
release. 1.4.5 and 1.4.6 repeated it in smaller form: a clang-only local
sanitizer build missed GCC's `-Werror=stringop-truncation`, and the Windows
suite under Wine was never run locally, so both failed after the tag.

**The gate is one command:** `make check-release` runs every job below, in the
same containers and with the same flags as CI and the release workflow. Run it
from a clean tree and paste its final summary into the release notes. Do not
tag while any line says `FAIL`. The individual commands remain documented for
debugging a failing job, but running a subset is not the gate.

**The rule is enforced mechanically, not by this document:**

- `make check-release` writes `.git/bialet-release-gate` with the commit SHA
  only when every job passed.
- `.githooks/pre-push` (installed by `make install-hooks`) refuses to push any
  `v*` tag unless that marker matches the tagged commit and is younger than 7
  days. A hand-made `git tag` cannot be published without it.
- `make tag VERSION=X.Y.Z` creates the annotated tag only for a clean tree with
  a matching marker; it is the normal way to tag.
- The release workflow's `Guard` job queries GitHub for the CI run of the
  tagged commit and fails before any build when its conclusion is not
  `success`. A tag on a red commit cannot publish a release.

- **macOS arm64 (host):**
  `make clean && make && make check && make check-mingw && make check-musl`.
- **Linux arm64 (required):** the release ships an `aarch64` archive and its GCC
  diagnoses warnings the x86_64 one does not. On an Apple Silicon machine the
  container is native:
  ```bash
  docker run --rm --platform linux/arm64 \
    -e DEBIAN_FRONTEND=noninteractive -e TZ=UTC \
    -v "$PWD:/src:ro" ubuntu:22.04 bash -c '
    apt-get update -qq && apt-get install -y -qq build-essential libsqlite3-dev \
      libcurl4-openssl-dev libssl-dev python3 curl sqlite3 tzdata >/dev/null
    mkdir /w && cp -a /src/. /w && cd /w && make clean && make -j4 && \
      ./tests/run.sh ./build/bialet 127.0.0.1 7712'
  ```
  `tzdata` is not optional: without it three timezone tests fail on a missing
  `Pacific/Kiritimati`, which is a container gap and not an arm64 bug.
  `DEBIAN_FRONTEND=noninteractive` is not optional either: the tzdata package
  otherwise blocks on its zone prompt and the run hangs with no output.
- **Linux x86_64 (required, same compiler family as the release):**
  - Start Docker if it is not running (`open -a Docker`, then wait for
    `docker info`). "Docker is down" blocks the release; do not tag without it.
  - Build with the release flags in `ubuntu:24.04` (or 22.04, the oldest
    supported) and run the whole suite there, not just `make`:
    ```bash
    docker run --rm -v "$PWD:/src:ro" ubuntu:24.04 bash -c '
      apt-get update -qq && apt-get install -y -qq build-essential libsqlite3-dev \
        libcurl4-openssl-dev libssl-dev python3 curl sqlite3 >/dev/null
      mkdir /w && cp -a /src/. /w && cd /w && make clean && make -j4 && \
      ./tests/run.sh ./build/bialet 127.0.0.1 7711 && ./build/bialet -T tests'
    ```
  - `make clean` is part of the command on purpose: the copy brings the host's
    `build/` directory with macOS Mach-O objects, and linking them inside the
    container fails with "file not recognized". Never copy `build/` into the
    container and expect the host's objects to link.
  - Why it is mandatory: clang on macOS does not diagnose GCC-only warnings
    such as `-Wformat-truncation`, and the release sets `-Werror`. Compiling is
    the minimum; the suite is what proves the binary.
- **Windows x86_64:** `make check-mingw` for the syntax gate, every time. The
  Wine suite (`tests/run.sh ./build/bialet.exe`) needs an **x86_64** Linux: on
  Apple Silicon a Docker container is `aarch64`, `wine64` accepts the binfmt
  entry and then cannot load the PE, and the suite reports `server process did
  not start`. Use `docker run --platform linux/amd64 ...` (emulated, slow) or
  the CI `Windows x86_64` job; say which one, and run the Wine suite when the
  container is already available.
- **Do not mix build directories.** The Windows crosscompile leaves PE objects
  in `build/`; a later host `make` reuses them and the link fails with "unknown
  file type". Run `make clean` before building for the host (or before the
  pre-commit `make check`) after any container/cross build.
- **Record the evidence.** Paste the commands and their final summary lines into
  the release notes/PR comment. A claim without the output is not a check.
- **If any of these fails, do not tag.** Fix, re-run, and only then create the
  tag. The release skill's Phase 2 must refuse to continue when Docker is down
  or the Linux suite has not run.

## Performance

- **Linux is the target; macOS is only the dev machine.** Performance work is
  judged on Linux, where it ships — a container or VM is enough for the ratios.
  macOS numbers are a hint, not a result: `fork()` is far more expensive there
  (~0.35 ms for a trivial child here, measured), the allocator gives freed pages
  back to the OS after an idle period (a framework VM boot after 5 ms of idle
  measured ~3x a boot right after a response), dmon uses FSEvents instead of
  inotify, and `RLIMIT_AS` cannot be enforced at all. A macOS-only measurement
  has already pointed in the wrong direction; re-measure on Linux before
  recording a win or writing it into `docs/performance.md`.
- **Compare on the same machine, alternating builds.** Single-run numbers drift
  with background load (compilers, test suites, other servers). Run A, B, A, B
  and compare the ratios, not absolute values.
- **Latency and throughput are separate claims.** Moving work out of the request
  (like the warm-VM lifecycle in `src/bialet_wren.c`) improves latency with
  think time and leaves throughput flat. Say which one moved, and include the
  case where nothing moves.
- **Profile before optimizing a handler.** The per-request budget is engine
  work: ~0.45 ms to boot the framework VM and ~0.30 ms to tear down its ~2,600
  objects, against ~0.05 ms of handler code. The breakdown and the numbers live
  in [Performance](docs/performance.md#where-a-dynamic-request-spends-its-time).

## Windows Build & Test (cross-compile on Linux)

Releases build the Windows binary on Linux (see `.github/workflows/release.yml`);
no Windows host is needed. The mingw sysroot must provide static `sqlite3` and
`openssl` libs (`/usr/x86_64-w64-mingw32/lib/{libsqlite3,libssl,libcrypto}.a`).

```bash
# Toolchain
sudo apt-get install -y gcc-mingw-w64-x86-64-posix wine

# Static Windows build -> build/bialet.exe
make clean && CC=x86_64-w64-mingw32-gcc make static
```

Fast syntax gate (no Windows host, no Docker): `make check-mingw` runs the
MinGW compiler over every source with `-c` (it never links). It skips cleanly
when mingw-w64 or the SQLite/OpenSSL target headers are absent, and it catches
`_WIN32` compile breakage (LLP64 `long` assumptions, unguarded POSIX calls,
socket/format types) long before a release. It does not replace the Wine run.

A skip is usable on a laptop and useless in CI, so the workflow runs
`make check-mingw MINGW_CHECK_ARGS=--require`, which fails instead of skipping.
`tools/mingw_headers.sh` installs the pinned SQLite (`sqlite3.h`) and OpenSSL
(generated headers only) targets into `/usr/x86_64-w64-mingw32` for that job;
it is headers-only on purpose, while `release.yml` still builds the libraries
for the actual binary.

## The other two artifacts `make check` never builds

`make` and the suite run against glibc on x86_64. The release also ships the
Docker image and the `-musl` archive (Alpine, musl) and the arm64 archive, and
both have gone red at tag time while every local check was green: 1.4.0 was
tagged with `-Wformat-truncation` errors that only musl's headers and
aarch64's GCC emitted. GCC's warning set is not the same across libc and
architecture, and the tag is public the moment it is pushed.

```bash
# musl: compiles the tree in alpine:3.25, the image the Dockerfile and the
# -musl release build against. Needs Docker; skips cleanly without it.
make check-musl

# arm64, on an Apple Silicon machine this is native, not emulated
docker run --rm --platform linux/arm64 \
  -e DEBIAN_FRONTEND=noninteractive -e TZ=UTC \
  -v "$PWD:/src:ro" ubuntu:22.04 bash -c '
  apt-get update -qq && apt-get install -y -qq build-essential libsqlite3-dev \
    libcurl4-openssl-dev libssl-dev python3 curl sqlite3 tzdata >/dev/null
  mkdir /w && cp -a /src/. /w && cd /w && make clean && make -j4 && \
    ./tests/run.sh ./build/bialet 127.0.0.1 7712'
```

CI runs both on every pull request (the `Linux musl (Alpine)` and
`Test (gcc, ubuntu-22.04-arm)` jobs), with `--require` for musl so a runner
without Docker fails instead of skipping green.

Run the suite under Wine by registering a binfmt handler so PE executables run
directly (needs root), then remove it when done:

```bash
sudo sh -c 'echo ":WinePE:M::MZ::/usr/bin/wine:" > /proc/sys/fs/binfmt_misc/register'
WINEDEBUG=-all ./tests/run.sh ./build/bialet.exe 127.0.0.1 7221
sudo sh -c 'echo -1 > /proc/sys/fs/binfmt_misc/WinePE'
```

Two tests fail under Wine but pass on Linux, and fail identically on a clean
`HEAD` build, so they are environmental, not regressions:

- `Nested relative import` (expects 200, gets 500)
- `folder.wren symlink no bypass` (expects 404, gets 403)

`tests/run.sh` detects a `.exe` target and skips both automatically (reported as
skipped, not failed), so the Wine run exits 0. On any other target they run as
usual. The symlink one is a Wine artifact: the stray root-level `_db.sqlite3`
(see Gotchas below) makes the planted `tests/sub.wren -> ../_db.sqlite3` symlink
resolve to an existing file, so the server answers 403 instead of 404.
Isolated, with no stray file present, it passes.

## Gotchas

- `bialet -r CODE` opens the default DB before running, so from a directory
  without an app root it creates an empty 0-byte `_db.sqlite3` in the current
  directory. `-t` / `bialet check` do not: they parse SQL against an in-memory
  database and never open or create the app's DB. Individual `-r` tests in
  `tests/run.sh` can still leave a stray file behind.
- `make clean` deletes **every** `_db.sqlite3*` under the tree
  (`find . -name "_db.sqlite3*" -type f -delete`), not just build artifacts.
  Intentional — do not "fix" it, and do not keep app data under the repo root.
- Before blaming a test failure on code, check for stray DBs with
  `find . -name "_db.sqlite3*"`.

## Documentation Tone

`docs/` is plain, technical, and no-nonsense — short declarative sentences,
minimal hedging, and open about limitations rather than marketing around them
(e.g. the "When NOT to Use Bialet" sections). Instructional in style:
second-person, code-first, with recurring "Pitfall" callouts that anticipate
common mistakes instead of only documenting the happy path. Security- and
correctness-conscious (repeated XSS/SQL-injection warnings). Match this voice
when editing or adding docs.

## Debugging

- Use `System.print(...)` inside Wren files for runtime logs on server stdout
- Live-reload uses inotify on Linux to watch `.wren` files (see `src/main.c`)
- On macOS, restart the server manually for changes
- **Core dumps are off.** `src/main.c` sets `RLIMIT_CORE` to 0 before the fork
  loop, because the process keeps the `--secret-key-file` deployment key in
  memory for its whole life and a dump from a fatal signal would contain it —
  with the default `core_pattern` written into the served directory, where the
  static handler would return it. To debug a crash with a dump, rebuild with
  `make -B EXTRA_CFLAGS=-DBIALET_ALLOW_CORE_DUMPS=1` (or set
  `BIALET_ALLOW_CORE_DUMPS` to 1 in `src/bialet.h`). The `-B` is required: the
  Makefile does not track flag changes, so a plain `make` keeps the objects
  built without it. Do not ship that build.

## C Editing Guidelines

- Preserve public APIs in `src/*.h`
- Avoid reordering exported struct/layout changes without adjusting consumers
- Prefer small, focused changes
- Run `make` then `make check` to validate

### C Naming Conventions

All user-defined identifiers use snake_case. CamelCase is prohibited for
functions, global variables, and static globals.

- **Functions:** snake_case, verb-first (action then object).
  - `install_cron()`, `trigger_reload_files()`, `create_bialet_query()`
  - Module-prefix names stay: `livereload_init()`, `bialet_run()`,
    `server_poll()`
- **Variables:** global and static-global variables are snake_case. Local
  variables keep their current names unless clearly poorly named.
- **Structs/typedefs:** keep their existing style (e.g. `BialetConfig`) — do
  not rename them.
- **Never rename:** standard C/POSIX functions, macros (`#define`), enum
  constants, strings, comments, or vendored third-party code (`wren_*`,
  `dmon.h`, `getopt.c`, `getopt.h`, `favicon.h`).

When renaming a function, update the definition, the header declaration, and
every callsite in the same change.

### clang-format

- Run `clang-format -i --style=file <files>` on every C/H file you touch.
- `.clang-format` enforces LLVM-based style: 2-space indent, 85-char column
  limit, `PointerAlignment: Left`, `SpaceBeforeParens: Never`.
- The pre-commit hook runs `clang-format --dry-run --Werror` on staged C/H
  files (vendored `wren_*`, `dmon.h`, `getopt.*`, `favicon.h` excluded) and
  rejects unformatted commits.

## C Security Rules

These rules prevent the most common and severe C vulnerabilities. Violations
will be flagged during code review.

### 1. Null-terminate network buffers before string ops

`recv()` does NOT null-terminate. Always read `sizeof(buf) - 1` bytes and
write `'\0'` after the last byte before passing the buffer to `strstr()`,
`strlen()`, `printf()`, or any function expecting a C string.

```c
// Correct
ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
if (n > 0) buf[n] = '\0';
```

### 2. Never use fixed-size buffers with dynamic content

If the size depends on caller input (headers, log messages, file paths), compute
the required size at runtime. Use `snprintf(NULL, 0, fmt, ...)` to measure, then
`malloc(needed + 1)` to allocate.

```c
// Correct — dynamic allocation
int needed = snprintf(NULL, 0, "HTTP/1.1 %d %s\r\n%s\r\n", status, desc, headers);
char *msg = malloc(needed + 1);
snprintf(msg, needed + 1, "HTTP/1.1 %d %s\r\n%s\r\n", status, desc, headers);
```

### 3. No large stack allocations

Never allocate unbounded arrays on the stack. Arrays > 4096 bytes risk stack
overflow, especially in recursive or nested call paths. Use `malloc`/`realloc`
for any array whose size is not trivially bounded at compile time.

```c
// Wrong — 80KB on stack, no bounds check
char *lines[10000];

// Correct — heap-allocated with growth
char **lines = malloc(capacity * sizeof(char *));
// ... realloc() as needed, free() at end
```

### 4. Check `ftell()` and `fseek()` return values

`ftell()` returns `-1` on error. Passing `-1` to `malloc()` or `fread()` causes
undefined behavior (typically a massive overflow). Always check before use.

```c
// Correct
long len = ftell(f);
if (len < 0) { fclose(f); return NULL; }
buffer = malloc(len + 1);
```

### 5. Validate filesystem paths with `realpath()`

Any user-controlled path must be resolved with `realpath()` and verified to be
within the allowed root directory. This prevents directory traversal attacks.

```c
// Correct
char resolved[PATH_MAX];
if (realpath(user_path, resolved) == NULL) return ERROR;
if (strncmp(resolved, root_dir, root_len) != 0) return ERROR;
// safe to use resolved now
```

### 6. Use `size_t` for lengths, not `int`

`int` overflows at 2GB on 64-bit systems and silently wraps to negative on
`len * 2` expressions. Always use `size_t` for buffer sizes, string lengths,
and allocation arithmetic.

```c
// Wrong
int len = strlen(s);
char *buf = malloc(len * 2 + 1);  // overflow possible

// Correct
size_t len = strlen(s);
char *buf = malloc(len * 2 + 1);
```

### 7. `trim()` must modify the buffer in-place

Advancing a local pointer without shifting content means callers still see the
original (untrimmed) string. Use `memmove()` to shift the trimmed portion to the
start of the buffer.

### 8. Prefer `snprintf` over `sprintf`

`sprintf` has no bounds checking. Always use `snprintf` with the actual buffer
size — never assume the output fits.

### 9. Check every allocation

Every `malloc`, `realloc`, `calloc`, and `strdup` call must have a NULL check.
Do not just `exit()` — clean up resources (close FDs, free partial allocations)
before returning an error.

### 10. Avoid format string vulnerabilities

Never pass user-controlled strings as the format argument to `printf`/`fprintf`/
`snprintf`. Use `"%s"` as the format and pass the string as an argument.
