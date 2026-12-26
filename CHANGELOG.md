# Changelog

Releases 1.2.6–1.2.13 were tagged and published on the
[releases page](https://github.com/bialet/bialet/releases); this file resumes at
1.2.14.

## Unreleased

### Changed

- CI is the single owner of the test matrix: it now also builds and runs the
  static/mimalloc Linux release configuration, the Windows binary under Wine,
  the musl archive and the Docker image, using `tools/ci` scripts that
  `tools/check_release.sh` runs locally in the same base images. macOS arm64 is
  tested by the local gate on the host (GitHub's hosted arm64 runners cancel
  queued jobs after 15 minutes); the Release workflow still builds its artifact
  on `macos-latest`.
- The Release workflow is triggered by CI completing on a release-bump commit,
  creates the annotated tag only after all builds and smoke tests pass, and no
  longer re-runs the test suite. A manual `workflow_dispatch` can republish an
  existing tag.
- Tests that fetched data from the network (the third-party emoji module and
  an external JSON document) use local fixtures so a release gate cannot fail
  on an external HTTP request.

## 1.4.9 — 2026-12-26

### Changed

- Default server pages (directory listings, error pages) use the docs' warm
  graphite palette and follow `prefers-color-scheme: dark`, replacing the
  previous blue-on-white and navy-in-dark styling.

## 1.4.8 — 2026-12-14

### Fixed

- `Expect: 100-continue` was never recognised with the standard space after
  the colon (`find_header()` returns the byte after `:`, so the value was 13
  bytes long and the compare never matched). Every client using it waited out
  its own ~1 s timeout, which is the stall the interim response was added to
  remove.
- Every request rejected in the header phase (400/431/505) held the single
  worker for 200 ms because the drain called `poll()` with a timeout instead
  of draining what was already buffered. It polls with a zero timeout now, so
  a rejected request costs one round trip again.
- `List.sort` was still quadratic on all-equal keys: the median-of-three pivot
  fixed sorted input, but Lomuto's strict compare sent every equal element to
  one side. A three-way (Dutch national flag) partition now handles them in
  one linear pass.
- A refused multi-statement query reported `Query Error: not an error`; it now
  says `Only one statement per query`.
- `Query.first()` disabled its `LIMIT 1` whenever the SQL text contained `--`
  anywhere, including inside a string literal. The check is quote-aware and
  also handles a semicolon before a trailing block comment.
- `--request-timeout` on Windows now warns at startup instead of being a
  silent no-op, and the docs say it is POSIX only. `docs/security.md` notes
  that the first cookie-less request writes one session row.

## 1.4.7 — 2026-12-14

### Fixed

- `--watch-skip` did nothing on Windows: the watcher reports paths with
  backslashes, so a pattern written with slashes (`css/site.min.css`) never
  matched. The generated file counted as a change, re-ran the command and
  reloaded the page in a loop.
- The GCC AddressSanitizer build crashed on the first statement of a startup
  migration (inside `sqlite3PagerSharedLock`, from its `memcpy` interceptor).
  SQLite memory-mapping is disabled under ASan; a normal build is unchanged.
  This is what made the 1.4.5 and 1.4.6 sanitizer CI job red.

### Changed

- Release tags are gated mechanically: `make check-release` runs every CI and
  release job locally (including the GCC sanitizer build and the Windows suite
  under Wine) and writes a marker; `.githooks/pre-push` refuses a `v*` tag
  without a fresh marker for its commit, and the release workflow refuses to
  publish when CI on the tagged commit is not green.

## 1.4.6 — 2026-12-14

### Fixed

- `save()` on a class instance requires a field for every column. The explicit
  column list is derived from `PRAGMA table_info` order zipped with the
  instance's fields, so an instance missing a column wrote its values into the
  first columns instead of failing the way the old column-less INSERT did. It
  now aborts with the field/column counts and writes nothing.
- The suite's overlong-URI test expected the Windows build to answer 400
  without logging, which was true only while its header buffer was 2 KiB. With
  the fixed 16 KiB buffer Windows returns 414 and logs the refusal like every
  other platform, so the test now asserts that everywhere. This is a test fix;
  1.4.5's Windows release job failed on it.

## 1.4.5 — 2026-12-14

### Added

- `-R`/`--watch-run` and `-S`/`--watch-skip`: run a command when a watched file
  changes. An app whose stylesheet is generated from sources (two files
  concatenated, whitespace stripped) no longer needs a second terminal with a
  tool-specific watcher: `bialet dev -R _scripts/minificar-css -S
  'css/site.min.css'` builds it once at startup, before the browser opens, and
  again on every save. `--watch-skip` lists the paths whose changes are not
  changes (comma-separated globs; `*` crosses `/`): they neither run the command
  nor bump `/_livereload`, which is what stops a command that writes its output
  inside the app tree from reloading the page and regenerating in a loop. Both
  are watcher options, not `dev` ones: a plain `bialet` start honors them, and
  `--no-watch` reduces `--watch-run` to its startup run. A command that fails is
  reported (`Watch command failed ...`) and the server keeps serving the
  previous files, the way a failed startup migration does not stop it.
- `--request-timeout SECONDS` bounds one handler by wall clock. When it
  expires the worker is killed and restarted (only that request is lost), which
  is a bound `-c`/`-C` cannot give: those count CPU time for the worker's whole
  life. Off by default.

### Changed

- `Query.save()` with an `id` is `INSERT ... ON CONFLICT(id) DO UPDATE`, not
  `REPLACE INTO`. The row is updated in place: columns absent from the value
  keep their contents, and `ON DELETE CASCADE` no longer deletes the row's
  children. Without an `id`, a `UNIQUE` conflict is now an error instead of a
  silent replacement.
- A session identifier is adopted only when this server issued it. A client
  that plants `BIALETSESSID` before login gets a freshly minted id instead;
  `Session.rotate()` remains the way to drop an anonymous pre-login session.
- Request headers are capped at a fixed 16 KiB on every platform (it was
  `BUFSIZ * 4`: 4 KiB on macOS and musl, 32 KiB on glibc). An oversized header
  block is answered with `431 Request Header Fields Too Large` after the unread
  bytes are drained, so the client receives the status instead of a TCP reset.
- A failed startup migration exits the process instead of serving an incomplete
  schema. A failure while reloading `_migration.wren` keeps the previous files
  serving.
- Cron ticks run with the same `-m/-M/-c/-C` limits as the HTTP worker; a
  looping job is killed instead of holding the supervisor forever.
- `Http` buffers at most 32 MiB of response body and 64 KiB of response
  headers, and a response body may contain NUL bytes.
- The secret key file must hold 64 hex characters or a passphrase of at least
  16 bytes; a shorter key was accepted with only its (tiny) entropy protecting
  the ciphertext.
- `make check-examples` fails when it finds no examples instead of reporting
  success, and the landing page has a validated snippet again.
- CI builds the musl, arm64 and Windows targets before a tag instead of after
  it, runs the suite under ASan and UBSan, and the release gate runs the
  in-process `-T` suite in addition to `run.sh`. The Docker image waits for the
  same platform jobs before it is pushed, and its base image is pinned.
- `Request.post` parses a form body for PUT, PATCH and DELETE too, not only
  POST, so `csrfOk` and form handlers work on those methods.
- An HTTP/1.1 request with a missing or duplicate `Host`, or a version other
  than 1.0/1.1, is refused (400/505) instead of being parsed as 1.1.
- `Http` returns response bodies byte for byte (no `trim()`), and
  `Cookie.forceSecure = true` marks every cookie `Secure` without trusting
  `X-Forwarded-Proto`.
- `-h localhost` (or any hostname) resolves to its IPv4 address; a host that
  cannot be resolved is reported as such instead of as "port in use".
- `bialet -v` also prints the embedded SQLite and curl versions.
- `Query` refuses a result with more than 100 columns instead of silently
  cutting the row, and a numeric option with an empty or non-numeric value
  (`-m ""`, `-p ""`) is refused instead of read as 0.
- A cron job that throws is reported and no longer skips the jobs after it.
  On shutdown the supervisor waits briefly for the worker and then kills it,
  so a wedged handler cannot outlive the supervisor on the port.
- Uploaded files are inserted in one transaction instead of one per part, and
  the framework tables are created after an app migration that did not call
  `Db.init`.

### Fixed

- `List.join(sep)` with a non-String separator segfaulted the worker
  (`join(null)`) or copied adjacent heap bytes into the result (`join([","])`).
  It raises a Wren error now.
- A handler that returned a byte string containing NUL had its body truncated
  at the first zero byte while `Content-Length` described the short copy.
- `Query.save()` on a `UNIQUE` conflict deleted the existing row, reset the
  columns absent from the map and cascaded its children away.
- A session identifier adopted from a client before login stayed adopted after
  login, which is session fixation. Only issued ids are accepted.
- A forged `Util.decrypt` envelope could ask for more PBKDF2 work than this
  build uses (up to about 1.6 s of the only worker). A raw key now requires
  `iterations=0`, and a passphrase may not request more work than the build
  itself uses.
- SQL: text after the first statement was silently dropped
  (`CREATE TABLE a; CREATE TABLE b` created only `a`), the placeholder count
  and bind return codes were ignored (`UPDATE ... SET b = ?` with no arguments
  wrote NULL over every row), every number was bound as REAL, `busy_timeout`
  was set after the PRAGMAs, an aborted `Query.each` left its cursor open, and
  `Db.clean` expired a session a row at a time, stripping the login row from a
  session used every day. `ATTACH` and `writable_schema` are disabled.
- `Query` and cookie parsing split on every `=`, so base64 padding and
  `?x=abc==` were truncated.
- `read_file()` reported a truncated read (or a directory) as a successful,
  shorter file, so a half-read migration or module could be compiled and run.
- Outbound `Http`: `HEAD` waited for a body until the timeout, a body with a NUL
  was sent truncated, an empty POST/PUT went out without `Content-Length`, the
  cookie jar replayed `tok=YWJjZA==` as `tok=YWJjZA`, and the Windows URL
  parser read past a short URL.
- Wren: `0...Num.fromString(\"nan\")` never terminated, `Num.fromString` accepted
  `nan`/`inf` and aborted on `1e999`, an allocation failure dereferenced NULL,
  recursion had no depth limit, `List.filled`/`String *`/`List *` were
  unbounded, and `List.sort` was quadratic on sorted input.
- `Json.parse` accepted numbers that are not JSON (`0x10`, `01`, `1.`),
  unescaped control bytes and embedded NULs, and had no input cap;
  `Json.stringify` emitted `infinity`/`nan` and bare numeric keys.
- `Markdown.html` returned an empty page for a document that begins with `---`
  and has no closing `---`, accepted a backslash-prefixed URL as relative, and
  dereferenced an unchecked `strdup`.
- The `-x` bytecode cache checked only the number of method symbols before
  replaying a blob, so a module could call the wrong method (or crash) when the
  symbol table had the same size in a different order.
- `read(/dev/urandom)` exiting on `EINTR` could kill the process during
  session-id generation.
- The signed-char DJB2 fallback produced a different password digest on x86-64
  and arm64 for a non-ASCII password; both spellings are now accepted when
  verifying an old hash.
- A static file named `a..b.txt` was rejected with 403 because the traversal
  check looked for `..` anywhere in the path instead of as a component.
- The Windows transport opened the browser through `system("start ...")` with
  the `--host` value, and waited for a body on a `HEAD`/204/304 response until
  the call timed out.

## 1.4.4 — 2026-12-13

### Fixed

- A response header value that mixed a control byte with an overlong UTF-8
  sequence could truncate the whole header block. The sanitizer rebuilt the
  value with a byte subscript, so `C0 80` became a real NUL, and the C side
  copied the block with `strlen()`, dropping `Content-Type`,
  `X-Content-Type-Options` and `Cache-Control` for that response. The value is
  now rebuilt byte by byte and the block is copied by length; a NUL is refused
  instead of truncating the head.
- An upload lease is no longer deleted when its 120 s deadline passes while the
  owning worker is still alive. The request-start sweep removed every expired
  lease, so once the temporary pool was full another worker could evict a part
  the first handler had already accepted and was still reading.
- `Query.each()` binds String parameters with `SQLITE_TRANSIENT`. The streaming
  path frees the query object before SQLite reads a bound value, so a static
  pointer made SQLite compare or store freed heap bytes.
- A `<status>.wren` error page's `Response` headers and cookies now reach the
  client. The header was read only for a request-backed run and then cleared
  for the error-page run, so `Set-Cookie`, `WWW-Authenticate` and the default
  `Cache-Control: no-store` were replaced by a header block with neither.
- A case-folded request for root-level Markdown (`/readme.md` for `README.md`)
  is refused on a case-insensitive filesystem, and an uppercase spelling of a
  lowercase file (`/NOTES.MD` for `notes.md`) is served. The rule classifies the
  on-disk name instead of the request spelling on every platform.
- A folder route whose name contains non-ASCII characters removes its prefix by
  byte count, so `Request.route()` segments are no longer shifted.
- A database reached through a symlinked `-d` (the usual data-on-a-volume
  layout) is created 0600 like a direct path; the database and its `-wal`/`-shm`
  are chmodded to 0600 after opening, so a different local user cannot read the
  pages.
- A UNC app root or `--secret-key-file` path keeps its leading separators on
  Windows, and an app root of `/` no longer refuses every path.
- `Http.urlScope_` and the redirect directory scan use byte offsets, so a raw
  UTF-8 host or path cannot be truncated into the wrong origin.

### Changed

- The multi-worker Caddy sample in the deployment guide overwrites
  `X-Forwarded-For`, like the nginx and Apache samples already did.
- The reference systemd unit runs as an unprivileged user with
  `NoNewPrivileges`, `ProtectSystem`, `ProtectHome` and a private `/tmp`; the
  Docker examples publish on loopback and pass `--user`, and `docker-compose.yml`
  defaults to a loopback publish.
- The external-modules page warns that an `http://` import is fetched without
  TLS and runs with app authority.

## 1.4.3 — 2026-12-12

### Changed

- The default ignore list no longer hardcodes `README*` and `AGENTS*`. Every
  Markdown file in the app root whose name starts with an uppercase letter is
  ignored instead — `README.md`, `AGENTS.md`, `CHANGELOG.md`, `PRODUCT.md` and
  the rest of a repository's own docs — while nested Markdown such as
  `docs/guide.md` is served normally. The check is a first-byte and `.md`
  suffix test on the basename plus a "direct child of the root" test on the
  path, so ordinary static requests do not pay for a glob scan. The rule is
  built in: `-i` replaces the list but cannot disable it. The list now defaults
  to `LICENSE*,*.json,*.yml,*.yaml,*.exe`.

## 1.4.2 — 2026-12-09

### Added

- `-n` / `--no-db` serves a tree without putting a database in it. The database
  becomes a throwaway file in the system temp directory, unlinked on exit, so a
  static site or a local preview never leaves a `_db.sqlite3` behind. SQL keeps
  working for the duration of the run, migrations and cron included. It cannot
  be an in-memory database: the supervisor opens the database, then forks the
  HTTP worker and every cron tick, and each one reconnects by path, so each
  process would get a separate empty copy. Combine it with `dev` for live
  reload: `bialet dev --no-db /path/to/site`. See
  [Options](docs/usage.md#options).
- A static musl build: `make static-musl` (Alpine 3.25) links SQLite,
  libcurl and OpenSSL in, and the release workflow publishes it as
  `bialet-vX-linux-x86_64-musl.tar.gz`. The install script picks that archive
  when `ldd` reports musl, so `curl -fsSL https://get.bialet.dev | sh` now works
  on Alpine: the regular Linux archive is linked against glibc and asks the
  loader for `/lib64/ld-linux-x86-64.so.2`, which musl systems do not have. See
  [Installation](docs/installation.md#releases).

### Fixed

- The install script aborted with "Unsupported architecture" on 32-bit x86
  instead of naming the architecture, and had no musl path at all; `i386`/
  `i686` now map to the `386` archive name.

## 1.4.1 — 2026-12-05

### Added

- `Query.each(block)` streams a result set one row at a time, handing the block
  the same `Map` that `fetch()` returns. A large `SELECT` (an export, a
  backfill, a report) no longer builds the whole list in memory: 200k rows peak
  at 123 MB instead of 166 MB, and the stream does not grow with the table.
  Parameters work like every other Query method (`.each(42) { |row| ... }`), and
  a block that aborts does not leak the cursor. See
  [Database](docs/database.md#query-object).
- `bialet -T` runs test files in parallel on POSIX: each worker process gets its
  own copy of the database, so per-file rollback is preserved. The default is
  the machine's cores capped at 4; `BIALET_TEST_JOBS` (1..8) overrides it. The
  output still lists files in directory order. See [Testing](docs/tests.md).
- `BIALET_CRON_TICK_SECONDS` (test-only) sets a shorter tick period and
  `BIALET_SOCKET_TIMEOUT_MS` (100..60000, test-only) the accepted-socket
  timeout, so the suite can prove time-bound behaviour in seconds.

### Changed

- A cron tick now runs in its own process instead of the supervisor. It no
  longer holds the run lock for its duration, so a tick waiting on an
  unresponsive host cannot delay the fork that replaces a crashed HTTP worker
  or a file-watch migration: with a tick blocked in an 8 s `Http` call the
  replacement answers in ~57 ms, against ~7.7 s before. A crashing or looping
  tick also cannot take the supervisor down, and a tick in flight is terminated
  on a normal shutdown. See [Cron](docs/cron.md).
- Cron ticks are aligned to the wall clock. `sleep(60)` after each tick added
  the tick's duration to the schedule, so a 20 s tick shifted the phase by a
  minute every three ticks and `Cron.at(4, 30)` silently missed that minute.
  A tick that overruns now skips its minute instead of moving every later one.
- Prepared statements are reused across requests (a bounded, per-process cache
  keyed by SQL text), which removes the parse and plan cost on every query.
  SQLite re-prepares them after a schema change; statements are reset and their
  bindings cleared on each use, and released before the connection closes.
- `Http` keeps one curl handle per process, so repeated calls to the same host
  reuse the TCP connection and TLS session instead of paying a handshake each
  time. Per-call options are reset, so no credential, header or body leaks into
  the next call.
- The `Http` call path does less shell work: `String.lower`/`upper` rebuild only
  the mapped code points, cookie parsing resolves the URL only when a
  `Set-Cookie` is present, the redirect location is scanned only on a 3xx, and
  response headers split on the first `:` instead of building and joining lists.
  Against a keep-alive upstream on the same machine, a call's p50 dropped from
  167 µs to 111 µs (C echo) and from 316 µs to 207 µs (Python HTTP); the fixed C
  setup and the response copy also got cheaper. The transport caches the header
  list by content and hands the response buffers over instead of copying them
  twice.
- The test suite is about 28 % faster (116 s to 84 s on this machine): the
  stalled-body test uses a 1 s socket timeout instead of 5 s, the worker-restart
  test kills the worker instead of burning its CPU limit eleven times, the
  `--no-watch` and cron-alignment windows were trimmed, and the cache-key test
  batches its 260 requests.

### Fixed

- 1.4.0 was tagged but never published: Linux x86_64, Linux arm64, Windows and
  the Docker image all rejected GCC-only diagnostics in the new test runner
  under `-Werror` (`-Wformat-truncation` from `snprintf("%s...")` into
  `PATH_MAX` buffers, and POSIX-only symbols compiled for Windows), while macOS
  passed. This is the first 1.4 release. The local MinGW gate that reported a
  pass is fixed too: it used the host's (macOS) sqlite and OpenSSL headers and
  `-fsyntax-only`, so it saw neither the target headers nor optimization
  warnings. It now compiles with the cross sysroot at `-O2` and reports a
  missing header as skipped, not as a pass.
- Response headers, URLs, query strings and cookies with more than one
  multibyte UTF-8 character were truncated: a slice end came from
  `String.count` (code points) while the start was a byte offset. A header
  `X-Utf8: ñandú-ñ` came back as `ñandú-`.
- `make check-examples` no longer leaves the three example servers running on a
  deleted temporary directory holding their ports; it killed the background
  subshell instead of the server.
- The parallel `-T` runner creates each worker's database copy with `mkstemp`
  (unguessable name, 0600) instead of appending an index to the temp database
  name and letting SQLite follow whatever was at that path.

## 1.3.3 — 2026-12-03

### Changed

- The installation guide now says when the Windows package managers pick up a
  release: WinGet's first submission goes through a pull request and Chocolatey
  moderates every version, while Scoop updates at publication. A fresh release
  showing nothing there is not a broken package.

### Fixed

- A security audit of the whole framework fixed nine confirmed defects:
  - The per-response write budget is capped at 15 seconds, so one slow reader
    of a large static file can no longer hold the only HTTP worker for minutes.
  - A served root whose absolute path contains `?` no longer resolves requests
    to a prefix outside the app root, and a file open that is not provably under
    the root now fails closed.
  - `_migration.wren` and `_app/migration.wren` saves are no longer dropped by
    the three-second file-watch debounce; every save runs `migrate()`.
  - A temporary upload is protected while its worker process is alive, not only
    for 120 seconds, so a second worker's flood cannot delete a file its
    handler has not read yet; a part that cannot be leased is refused with 507.
  - ISO week calculation no longer recurses without bound when the C library
    cannot represent a date (for example `1800-01-01` on macOS), which used to
    kill the worker; `Date` constructors now validate their fields.
  - `Session.set` stores `null` as SQL NULL and refuses a `Bool` instead of
    persisting a truthy empty string, and session values round-trip as text.
  - `Random.new()` is seeded from the operating system CSPRNG, not the clock,
    so two generators created in the same second differ. The docs now state
    that the generator is not cryptographic and point tokens at
    `Util.randomString`.
  - `Http` refuses caller-supplied framing headers (`Host`, `Content-Length`,
    `Transfer-Encoding`, and the other hop-by-hop names), and the Windows
    transport requires and decodes chunked responses instead of treating a
    truncated one as success.
  - A `/_livereload` request refused with 403 while live reload is disabled is
    written to the access log like any other refused private path.
- The deployment guide overwrites `X-Forwarded-For` with the proxy's observed
  address in every nginx block, documents Caddy's `response_buffers`, and the
  documentation build installs a hash-pinned dependency lock instead of
  resolving unpinned transitive packages from PyPI.

## 1.3.2 — 2026-12-02

### Fixed

- The Chocolatey package was rejected by `choco pack` with
  `CHCU0002: <license> elements are not supported in Chocolatey CLI`: the nuspec
  used `<license type="expression">` and now uses `<licenseUrl>`. WinGet, Scoop,
  Homebrew, Docker and the PPA published 1.3.1; Chocolatey starts at 1.3.2.

## 1.3.1 — 2026-12-02

### Fixed

- `bialet init` did not compile with GCC: `-Werror=format-truncation` rejected
  the path joins, so the 1.3.0 tag built on macOS and Windows but not on Linux
  x86_64/arm64 or in the Docker job. Paths are now joined with an explicit
  bounds check, and the Linux build is part of the release gate.

## 1.3.0 — 2026-12-02

### Changed

- A dynamic request no longer pays for building and tearing down the framework
  VM. After each response the worker frees the spent VM and pre-boots one
  fresh, request-free VM for the next request, so ~0.75 ms of framework boot
  and ~0.3 ms of teardown happen while the client is not waiting. With a few
  milliseconds between requests, median latency drops from 1.9 ms to 0.27 ms on
  the Linux benchmark and from 2.5 ms to 0.6 ms on macOS; throughput and RSS are
  unchanged. The measured breakdown and both platforms are in
  [Performance](docs/performance.md#where-a-dynamic-request-spends-its-time).
- `Util.sha256` uses OpenSSL's hardware-accelerated `SHA256()` when the build
  has it (~8x faster on bulk input: 5.0 ms → 0.63 ms for 1 MB on an Apple M3).
  The portable FIPS 180-4 loop stays as the fallback for builds without
  OpenSSL, and the digests are identical.

### Fixed

- `Util.hash(null)` no longer hashes the four characters `"null"`: an empty
  form field silently became a credential, and `Util.verify(null, hash)` then
  matched it. `hash` aborts on null; `verify` returns `false`, so a missing
  request field is a failed login instead of a match or a crash.
- [Security](docs/security.md#password-storage) described password hashes as a
  single-round salted SHA-256 and told users to bring their own KDF. Hashes
  have been `pbkdf2$600000$<salt>$<hash>` for several releases; the page now
  states the format and the ~100 ms cost, and adds a SQLite-backed login
  throttle so the per-attempt cost cannot be turned into a CPU-exhaustion
  vector.
- `bialet -T /path/to/app` reads the tests it just listed when an ancestor of
  that path is a symlink (macOS's `/var` → `/private/var`, which is what
  `mktemp -d` returns): the target is resolved once before the runner opens
  files with `O_NOFOLLOW`.
- The reverse-proxy examples are production-shaped for nginx, Apache and Caddy:
  `X-Forwarded-For` is overwritten instead of appended (per-IP login throttling
  reads the first entry), body caps, upstream timeouts, buffering, TLS 1.2+,
  HSTS and login rate limits where the proxy supports them.

### Added

- `bialet init [dir]` scaffolds a new app: `index.wren` plus a `_tests/index.wren`
  that already passes `bialet -T`, so `check` and the test runner work from the
  first command. It creates the directory chain, refuses a directory that
  already has either file, and does not create `_db.sqlite3`.
- Releases now also publish to WinGet (`winget install Bialet.Bialet`),
  Chocolatey (`choco install bialet`) and a Scoop bucket (`scoop bucket add
  bialet https://github.com/bialet/scoop-bialet`). All three ship the same
  `windows-x86_64.zip` and the SHA256 published in `SHA256SUMS`, so each
  installs the binary the release page offers. Every channel is optional: it
  publishes when its credentials exist and otherwise logs a warning and skips
  the push, so a release never fails over a package that is not registered yet.
  The one-time setup for each is in `packaging/README.md`.

## 1.2.30 — 2026-12-01

### Added

- [Cron Tasks](docs/cron.md) now explains where a tick runs: in the supervisor,
  on the same lock `fork()` takes. Blocking work in a tick — an outbound `Http`
  call above all — delays a start or a restart by its own duration, so the page
  asks for short ticks and small per-call timeouts.

### Changed

- The AI prompt page is split in two. Part 1 keeps philosophy, Wren, routing,
  views, database, models, controllers, request/response, security and styling;
  Part 2 holds dates, optional filters, shared logic, sessions and auth, cron,
  uploads, external modules, Markdown, JSON APIs, HTMX, the worked example and
  the tests. Two buttons copy Part 1 alone or the full prompt; Part 1 is about a
  third shorter, which is what a normal app needs.

### Fixed

- A first cron tick that does network I/O no longer keeps the server from
  answering. The cron thread used to start before the fork that creates the
  HTTP process, and a tick holds `run_mutex` for its whole run while the
  `pthread_atfork` prepare handler waits on that same mutex: the port was
  listening but nothing replied until the tick ended. The thread now starts in
  the supervisor once the child reports ready, so a fresh server answers in
  milliseconds even when the first tick spends 20 s on an unresponsive host.
  `1.2.29` and every earlier release are affected; Windows has no `fork()` and
  never was.
- A `fork()` that does have to wait for a background run now says so instead of
  hanging silently: after 100 ms the supervisor logs
  `fork delayed <N>ms by a background run`, naming the cron tick or the
  file-watch migration and the `Http` timeout that would shorten it.
- [Pitfalls](docs/pitfalls.md) and [Recipes](docs/recipes.md) said a `Query`
  takes three positional arguments. It takes seven; eight or more fails with
  `Query does not implement 'fetch(_,_,_,_,_,_,_,_)'`.

## 1.2.29 — 2026-11-24

### Added

- The test runner gained a module-level API. Each `_tests/*.wren` file is now
  its own Wren module: relative imports (`import "../_app/components"`) and
  the top-level variables of `_tests/_init.wren` work as expected. Every file
  runs inside a savepoint that is rolled back afterwards, so one test cannot
  see another file's rows and the order files are collected in stops
  mattering.
- `Fixture` installs a `Request`/`Response` without the router, for testing
  components and domain classes that read `Request`, `Cookie` or `Session`.
  `Test.stubHttp` replaces outbound `Http` responses process-wide (including
  calls made from a route handler) and `Test.httpCalls` lists the matched
  calls. `Test.freezeTime` pins `Date`/`Cron`, and `Test.randomSeed` makes
  `Util.randomString` deterministic; the runner resets both before each test
  file. See [Testing in Bialet](docs/tests.md).
- `Db.migrate` is atomic: its statements and the row in `BIALET_MIGRATIONS`
  commit or roll back together. `BEGIN IMMEDIATE` serializes concurrent
  workers, and a migration that fails leaves no partial schema. The optional
  third argument (`false`) is the documented escape hatch for `VACUUM`,
  `PRAGMA journal_mode` and `PRAGMA foreign_keys = OFF` rebuilds.
- A migration string is split on the semicolons that really end a statement:
  `;` inside strings, quoted identifiers, comments and `CREATE TRIGGER ...
  END;` bodies no longer tears the migration apart. `BIALET_MIGRATIONS` stores
  a SHA-256 of the SQL; editing an already-applied migration logs a warning
  instead of silently doing nothing. Older rows are backfilled and the version
  column gets a unique index.
- Documentation: a from-scratch testing guide (`tests.md`), reusable
  components and large-app structure in `template.md` and the AI prompt, and
  the migration/deployment pages updated for the new behavior.

### Fixed

- `bialet -t` no longer reports a bogus syntax error for an `ALTER TABLE ...
  ADD COLUMN` whose table the validation database has not created, and it no
  longer skips a real syntax error in the rest of the statement: a `SELEC` in
  a trigger body, an incomplete `ALTER`, or garbage after a failed statement
  now fails the check. Semicolons inside quoted defaults and comments are part
  of the statement.

## 1.2.28 — 2026-11-23

### Added

- Static files are typed by extension following MDN's common MIME types: fonts
  (`font/woff2`, `font/woff`, `font/ttf`, `font/otf`,
  `application/vnd.ms-fontobject`), `image/webp`, `image/avif`, `image/apng`,
  `image/bmp`, `image/tiff`, the common audio and video containers,
  `application/wasm`, web manifests, source maps, feeds, CSV and Markdown.
  JavaScript is `text/javascript` (RFC 9239) and `.ico` is
  `image/vnd.microsoft.icon` (IANA); text types name UTF-8. Anything else is
  still `application/octet-stream`, and every static response keeps `nosniff`.
- A `favicon.ico` in the app root is now served instead of the embedded icon.
  The embedded blob remains the fallback when the root has no such regular
  file.

### Fixed

- `bialet check` (and `-t` on a directory) skips `_tests/`: those files only
  compile under `-T`, which loads the `Test`/`Tests` prelude, so a healthy
  suite made a tree check fail with "Variable is used but not defined". An
  explicitly named file is still checked.
- `bialet -T -q` silences the whole run, and a migration that fails to compile
  or apply now fails the run and replays its diagnostics to stderr instead of
  disappearing into the discarded sink. An empty suite prints
  "No tests found." even under `-q`, so a CI gate cannot pass silently.
- `bialet -p 0` reports the kernel-assigned port in the banner and to callers
  instead of `:0`. An explicit busy port still fails with exit 1.
- The compile-error prefix keeps the line number for long module paths: the
  1 KiB buffer is left-truncated with `...` instead of dropping ` line N`, and
  a null module name is no longer formatted with `%s`.
- A bare HTML literal used as a statement is reported once, at its line, as
  "HTML literal used as a statement is discarded; add 'return' or assign it."
  It no longer surfaces as "Expect method definition" at the end of the file,
  and a statement body that keeps its newline no longer consumes the next
  statement.
- A failed import no longer prints a `Stack Error` frame that names the
  importer's `import` line. The compilation errors and the "Could not compile
  module" message remain, every other runtime error keeps its trace, and the
  test runner still learns the failure line.

### Documentation

- `docs/deployment.md` and `docs/hosted-deployment.md` state that caching,
  revalidation and compression belong to the reverse proxy. They document two
  safe cache shapes (a proxy-served public asset directory, or `proxy_cache`
  that honours Bialet's `no-store`), the `proxy_ignore_headers` trap, the
  `/notes/42.css` deceptive-URL case, the BREACH caveat for secret-bearing
  dynamic pages, and gzip/brotli type lists that skip already-compressed
  formats. The recommended asset location sets `nosniff` itself.
- The check and quiet-mode pages match the new behaviour (`_tests/` is skipped
  by the tree walk; `-T -q` also hides migration and `System.log` output, and
  migration failures are replayed).

## 1.2.27 — 2026-11-23

### Added

- `-l` records one line per served request with the response status, body bytes
  actually written and elapsed milliseconds, emitted after the response.
  Pre-parse 400 and 413 rejections are logged from the request line; local
  `/_health` and live-reload polls stay unlogged.
- A block or method body that starts with an HTML literal may begin on the line
  after `{`, so the natural multi-line `map` renders instead of failing with a
  cascade of "Expect newline after statement" errors. A code body that starts
  there still returns `null`; inside `{{ }}` the compiler now warns once per
  file, while outside a template it stays silent.

### Documentation

- `docs/hosted-deployment.md` assembles the hosted recipe end to end: immutable
  release root, external database and log, `umask 0077`, a hardened systemd
  unit, the proxy block, a health-gated swap, backups and rollback.
- The template, language, prompt and JSX-migration pages document the two
  block-body rules, and `docs/pitfalls.md` gains the code-body entry.

## 1.2.26 — 2026-11-22

### Fixed

- The macOS release binary was built on `macos-latest` (macOS 26) with clang's
  default deployment target, so it carried `minos 26.0`. macOS 15 and earlier
  killed it with `SIGKILL`, and the install script reported "Installation
  verification failed". Darwin builds now set
  `MACOSX_DEPLOYMENT_TARGET=11.0`, so the release runs on every supported Mac.

## 1.2.25 — 2026-11-22

### Added

- `Query.query`, `fetch`, `first`, `val`, `toNum` and `toBool` accept up to
  seven positional parameters. More than seven still has to be a list.
- `bialet -t` now also parses every backtick query literal with SQLite. It only
  prepares the statements, so nothing runs and no migration is applied. Only
  syntax errors are reported; missing tables, columns and functions are ignored
  so a fresh database and a `CREATE` followed by an `INSERT` still pass.
- `Markdown.list(dir)` returns the sorted bare filenames of the public
  `.md`/`.markdown` files in a directory, and `Markdown.meta(file)` reads
  leading flat front matter as a `String` map. Private names, symlinks and
  non-regular files are skipped, and both stay inside the app root.
- `bialet -r` resolves relative imports against the app root through the normal
  module loader, so `import "lib"` works while `../outside` is still refused.
- `-W` / `--no-watch` starts a server without the file watcher: live reload is
  off and saving `_migration.wren` or `_cron.wren` does not re-run it. The
  startup migration and cron install still happen, so a restart applies a saved
  migration. `bialet -t` is the recommended way to check the file first.
- `Date.hour`, `Date.minute` and `Date.second` as singular aliases of the
  existing plural getters.
- `Null.toNum` returns `0` and `Null.toBool` returns `false`, so missing values
  can feed arithmetic and conditionals without a separate null check.
  `Map.get(key, default)` already provided the map counterpart and is now
  documented and tested.

### Changed

- `Query.first()` no longer appends a second `LIMIT 1` when the query already
  has a top-level `LIMIT`. It also ignores the word inside strings, quoted
  identifiers, comments and subqueries.
- `bialet -t` compiles the target and its local imports instead of executing
  them. A page that imports a layout no longer prints a runtime `Stack Error`,
  and validating `_migration.wren` no longer applies it.
- The test suite starts on port 7200 by default instead of 7001, which is
  commonly occupied by a development server.

### Fixed

- `Markdown.list()` rejected symlinks and non-regular files with `lstat` and
  `S_ISLNK`, which MinGW does not provide, so the Windows cross-build failed.
  A portable `path_kind_no_follow()` now uses `lstat` on POSIX and
  `GetFileAttributesW` reparse-point checks on Windows.
- `bialet -r` treated a Windows absolute module path (`C:\...`) as a remote URL
  because it contains `:`, so relative imports failed with `Import type not
  supported.` Remote modules are now recognized by their real prefixes
  (`http://`, `https://`, `gh:`), and a colon in a local path stays local.

### Documentation

- `return <tag>` is documented as valid on the same line and inside a
  multi-line method body; a newline ends the statement, Python-style, and
  `return` is not allowed inside a block callback.
- `{{ }}` is documented as interpolation inside an HTML literal only, and a
  block body is one expression (closer to `x => {}` than `x => (...)`).
- `String.count` is documented as code points while indexing, `indexOf` and
  ranges use byte offsets; `.bytes.count` gives the byte length.
- The built-in `random` module, its seeding and its full method set are in the
  Wren guide and reference.
- Migration SQL is documented as a backtick query literal; double-quoted Wren
  strings are single-line and fail with `Unterminated string.`
- `Markdown.file()` still skips front matter, and converting its `HtmlNode` to a
  `String` loses the safe marker, so interpolation escapes it until `.raw` is
  used again.

## 1.2.24 — 2026-11-18

### Changed

- A getter and a zero-argument method can no longer share a name in the same
  class: `met { ... }` plus `met() { ... }` is now a compile error instead of
  letting the last declaration win. The no-paren call `obj.met` would be
  ambiguous. Core members that declared both (the `Query` zero-argument
  helpers, `List.reverse`, `File.save`/`temp`/`destroy`, `Response.cors`) keep
  the method, so both spellings continue to work through the fallback.

### Fixed

- Starting a server on a port that already has a listener now fails instead of
  starting silently shadowed. `SO_REUSEADDR` lets a wildcard bind (`-h
  0.0.0.0`) share a port with a listener bound to a specific address, so
  `bialet -p 7123 -h 0.0.0.0` used to start "fine" while the kernel kept
  routing `127.0.0.1:7123` to the server already running there. The port is
  probed with a `connect()` before binding, and an answer counts as taken (the
  default 7001–7010 range still moves on to the next free port).

## 1.2.23 — 2026-11-18

### Added

- The compiler explains a `get name { ... }` / `set name { ... }` declaration
  instead of reporting only `Expect '{' to begin method body.`: it names the
  member and shows the getter, method or setter spelling Wren expects. A valid
  `get { ... }` or `get(x) { ... }` member is unaffected.
- `Request.scheme`, `Request.host`, `Request.baseUrl`,
  `Request.absoluteUrl(path)` and `Request.fullUrl` build absolute URLs from the
  request. The scheme follows `X-Forwarded-Proto`/`Forwarded`, the authority is
  the `Host` header (never `X-Forwarded-Host`), and `BIALET_BASE_URL` in
  `BIALET_CONFIG` overrides both for canonical links, emails and cron.
- A zero-argument method can be called without parentheses: `obj.name` looks
  for the getter `name`, and when the class has none, calls `name()`. The
  fallback is one-way (`count()` never reads the `count` getter), a getter
  still wins when both exist, and `Klass.new` or `list.clear` now run without
  parens.
- `isBlank` and `isFilled` getters on every object. `null`, whitespace-only
  strings and empty sequences are blank; `false` and `0` are values and are
  not. `isFilled` is the exact inverse. `isEmpty` keeps its zero-elements
  meaning.
- `Date` arithmetic: `date + n` and `date - n` shift by **seconds**,
  `date - otherDate` returns the seconds between them (same as `.diff`), and
  `date + otherDate` is refused with an explanation. `Date.new(seconds)`,
  `Date.new(seconds, tz)` and `Date.fromUnix(seconds, tz)` read epoch seconds,
  the same unit as `.unix`.
- `Date.addDays(n)` shifts the civil date by whole days while keeping the wall
  clock and zone, so leap days, month ends, year boundaries and DST changes are
  handled without a 86400-second approximation.
- `Request.get`, `Request.query`, `Request.post`, `Request.route` and
  `Request.header` take an optional second argument returned when the value is
  missing. Only `null` triggers it (and for `route`, a missing or empty
  segment): an empty POST field stays `""` and a bare query flag stays `true`,
  which `|| default` could not express safely.
- `Test.withCsrf()` submits a CSRF-protected form in one call: it GETs the
  route that rendered the form (or one passed as a route string, or an earlier
  `Test` / `TestResponse`), copies the hidden `_bialet_csrf` token into the form
  data and POSTs on the same cookie-jar session. A raw String or multipart body
  aborts, because it has nowhere to add the field.

### Fixed

- `Date` converted a wall clock inside a DST period as if it were standard
  time: the `struct tm` passed to `mktime()` had `tm_isdst = 0`, so `.unix` (and
  `format("#s")`) came back one hour early in a zone that observes DST. `-1`
  now lets the C library decide.

### Documentation

- `docs/recipes.md` adds a shared POST action route (hidden `action` field,
  CSRF-wrapped form helper, local-only `safeBack`) and a multi-step form whose
  answers travel in the query string; the dates recipe uses the core `Date`
  API. `docs/forms.md` links to both.
- The `get`/`set` pitfall documents the new compiler hint.
- The `Request` reference, configuration, deployment and prompt guide document
  the public URL helpers, `BIALET_BASE_URL`, the proxy headers they depend on
  and Host-header injection.
- The Wren guide, pitfalls and prompt guide describe the no-paren method
  fallback, what it does to getter/method pairs, and why the reverse is not
  supported.
- The Wren guide, core-extensions reference, pitfalls and prompt guide document
  `isBlank`/`isFilled`, their `false`/`0` semantics and the difference from
  `isEmpty`.
- The date pages, pitfalls, `Date` reference, prompt guide and dates recipe use
  the new arithmetic and drop the "no `+`/`-`, no timestamp constructor"
  instructions.
- `docs/reference.md` and `docs/prompt-guide.md` show the new `Request`
  default overloads as the recommended form and keep the null pitfall: a
  default replaces only a missing value, never an empty field.
- `docs/tests.md` documents `.withCsrf()` with its three call forms, the
  raw-body limitation and the manual `.csrf()` flow it builds on.

## 1.2.22 — 2026-11-17

### Fixed

- `BIALET_TIMEZONE` applies to cron jobs and every request, not only to
  migrations. `Db.init` installed the zone in the migration VM; each request and
  cron pass runs in a fresh VM, so both silently kept the process zone. The
  runtime reads the row once at startup and the `Date` primitives fall back to
  it, and an invalid value is logged once at startup instead of once per VM.
- The `YYYY-MM-DD HH:MM:SS` prefix of every log line follows
  `BIALET_TIMEZONE` instead of the process zone, so a server configured for a
  zone no longer logs in the OS zone. The stamp is computed with the configured
  zone applied around the conversion, so it stays right even if the process
  zone changes after startup.

### Changed

- `BIALET_TIMEZONE` is also installed as the process `TZ`, so SQLite's
  `localtime` modifier (`datetime(createdAt, 'localtime')`) uses the app zone.
  What SQLite stores does not change: `CURRENT_TIMESTAMP`, `date('now')` and a
  `DEFAULT CURRENT_TIMESTAMP` column stay UTC, and so does the retention that
  compares them.

### Documentation

- The configuration, date and database pages document `BIALET_TIMEZONE`: the
  restart requirement, the POSIX sign of string zones, the log prefix, SQLite's
  `localtime` modifier, and why stored timestamps stay UTC.
- The `Date.now` reference entry no longer claims UTC: `Date.now` is
  `Date.new()`, which returns the application-zone wall clock with no offset
  (`.unix` is the unambiguous instant), matching the pitfall page.

## 1.2.21 — 2026-11-17

### Added

- `-x` / `--cache` keeps compiled user `.wren` files in memory and serves an
  unchanged route file from its stat signature; the framework and core modules
  are always replayed from the bytecode cache. User entries are capped at 256
  and 64 MiB, oldest first.
- Linux release builds and the Debian package link mimalloc
  (`make MIMALLOC=1` for local builds).
- A Linux performance harness under `bench/`.

### Changed

- `-c` / `-C` are CPU seconds (defaults 3600 / 7200), as the help text already
  said; the man page called them percentages.
- `-m` / `-M` are clamped to the inherited address-space limit, and `0` means
  no limit of their own. They are enforced only on Linux; macOS and Windows
  print a warning when they are set.
- `bialet dev` turns on live reload and the error page for that run only and
  no longer writes them into the database.
- `Markdown.file()` reads only `.md` and `.markdown` files.
- A numeric `Date` zone is the UTC offset the docs describe (`-3` is UTC-3; it
  was applied with the opposite sign). A string zone must be a zone name or
  `UTC±h[:mm]`; anything else raises. A zone applies to one `Date` value only.
- `Json.tokenize` and the Wren JSON scanner behind it are removed;
  `Json.parse` (the C parser) is unchanged.
- `Request.body` keeps its line feeds.
- `Response.header()` refuses `Content-Length`, `Transfer-Encoding`,
  `Connection` and the other framing fields, and names with a space.
- HEAD responses carry no body; 1xx, 204 and 304 carry neither body nor
  `Content-Length`.
- A new database and a new `-l` log file are created `0600`.
- `BIALET_LOGS` keeps 30 days and at most 100,000 rows, each cut at 4096
  bytes; the access log cuts the request target at 512 bytes.
- The supervisor backs off (up to 30 s) only for a child that dies before it
  can serve, and never stops on its own; a worker killed by a request is
  restarted at once.

### Fixed

- Windows: cron jobs run at startup, file-watch reloads run on the main loop,
  and a migration saved inside the reload debounce is no longer dropped.
- A multipart `Content-Type` as the last header lost its final byte.
- A malformed `Content-Length` answers `400`, not `413`; `414` has its reason
  phrase.
- A query value shaped like a private path (`?next=/_x`) is no longer refused
  with `403`.
- `Http.get` of a body larger than the GC budget wrote into a freed list and
  crashed the worker.
- `Util.reverse` and `Util.getPositionForIndex` are linear.
- A stored `BIALET_TIMEZONE` the zone rules refuse is ignored with a log line.
- The server binary builds with GCC 13 again.

### Security

- Request parsing: a request line must be exactly `METHOD SP target SP
  version`, and every header line `name:value` with a visible-ASCII name, so the
  C framer and the Wren request map read the same request.
- Windows: a path component ending in `.` or space, or containing `:` or `\`,
  is refused, and the `.wren`/ignore-list decision uses the name Windows
  opens (it served route source for `/hello.wren.`).
- The response write has a total deadline (30 s plus the body at 64 KiB/s).
- The bytecode cache keys collapse separator runs and the table is bounded.
- The `-d` guard re-checks the database location after the file exists, and
  both `-d` and `-l` refuse a path under `.well-known`.
- `Util.isHttpsRequest` parses `Forwarded` / `X-Forwarded-Proto` instead of
  matching a substring.
- Multi-worker deployments: an upload another worker is still serving is
  never evicted from the temporary pool.
- The Date zone swap is serialized with the log stamp on the supervisor's
  threads.
- Release: actions.lock is verified before any release or manual PPA job,
  mimalloc is fetched by commit and SQLite/OpenSSL by SHA-256, the docs build
  runs without the write token, and the PPA workflow validates its tag and
  series before writing `$GITHUB_ENV`.

### Documentation

- The proxy examples proxy every request (no `root`/`DocumentRoot` on the app
  directory), deny private paths while keeping `/.well-known/` open, set
  `X-Forwarded-Proto`, drop a client `Forwarded`, and no longer label
  responses cacheable by suffix.
- The man page documents `bialet dev` as run-only with a production warning,
  HTTP/1.1, CPU seconds, `-k` and `-x`.
- Usage and security docs cover `-l` rotation and permissions, the `-m`/`-M`
  platform matrix and the Date zone rules.

## 1.2.20 — 2026-11-16

### Added

- Tests for the parts of the documented surface that had none: ignored-file
  patterns, `Response.file` and its untrusted-type policy, `.wren` error pages,
  runtime-error recovery, HtmlNode raw-vs-escaped rendering, the Markdown
  syntax table and its URL filtering, four-parameter and `LIMIT ? OFFSET ?`
  queries, last-value-wins form fields, cookie option overrides and
  proxy-aware `Secure`, custom CORS headers, folder-route precedence,
  `Cookie.parseHeader`, null-safe accessors, `Json.stringify` escaping,
  class-instance `save()`, list-form migrations, foreign keys, `Config.bool`
  truthiness, the 4-argument `File.create`, the numeric `Date.tz` setter and
  the secret-key-file guards.
- `make check-examples` now also runs `bialet -T docs/examples` and
  `tools/check_docs_apps.sh`, which boots the guestbook, styled guestbook and
  inventory example apps and walks their flows (login, CSRF, multipart create,
  search, photo, delete, logout).
- Cron jobs are tested to actually run, including the 3-argument
  `Cron.at(hour, minute, dayOfWeek)` form.

### Fixed

- `Cron.at(hour, minute, dayOfWeek)` raised `Date does not implement 'weekday'`
  on every tick; the getter is `dayOfWeek`.
- `Date.tz=` was documented but missing. Numeric offsets such as
  `date.tz = -5`, which the docs use, reached the native date primitives
  unchanged and failed with "Timezone must be a string."
- `Db.migrate(version, [...])` accepted a list per the documentation but
  stringified it into invalid SQL. Lists are now applied in order.
- `.wren` error pages were executed but always answered `200`: the response
  default status overwrote the error code. They now keep the error status
  unless the page calls `Response.status()`.
- A Markdown link or image URL containing parentheses swallowed only up to the
  first `)` (leaking the rest as text) and an unsafe image emitted an `<img>`
  with an empty `src`. URLs are matched with nesting, and a rejected image now
  renders its alt text.
- `error =` assignments while reading the Wren response cleared an error raised
  by the status guard, so `Response.status(1e300)` logged the error and still
  served the body with `200`.
- The documented `README*/AGENTS*/...` ignore list and the `.well-known`
  exemption are covered by tests again after the docs example suite had rotted
  (it referenced renamed routes and content).

### Security

- `Http` request bodies no longer crash the worker: `postData` stringifies
  values `Json.stringify` has no branch for (instances, `Date`, `HtmlNode`),
  and the native `http_call` primitive validates every string argument.
- `Response.file` treats the uploader-supplied `Content-Type` as untrusted.
  Only script-free media types are served inline; HTML/SVG and unknown types
  are sent as `application/octet-stream` with `Content-Disposition: attachment`.
  Responses now carry `X-Content-Type-Options: nosniff`; Wren-rendered
  responses add `Cache-Control: no-store`.
- Requests with a duplicate `Content-Length` or any `Transfer-Encoding` are
  refused with `400` instead of being framed differently by Bialet and a proxy.
- An over-long request target is refused with `414` instead of being truncated
  into a different route.
- `libcurl` is configured with `CURLOPT_NOSIGNAL`, so a DNS timeout cannot
  deliver `SIGALRM` to another thread and kill the process.
- The secret key file is opened with `O_NOFOLLOW` and `fstat`-checked, closing
  the stat/open race.
- `Response.status` accepts only integral values in 100–999 instead of casting
  an arbitrary double (undefined behavior).
- `-b/-m/-M/-c/-C` reject values that overflow `long`/`int`/`size_t`.
- The `-d`/`-l` in-root guards no longer accept a file under `.well-known`
  (which the static handler serves despite the `_`/`.` rule).
- A `..` in the query string is no longer treated as a path-traversal attempt.
- Unterminated Markdown emphasis no longer copies the following byte raw, and
  an empty table cell no longer forms a pointer before its buffer.

### Documentation

- The prompt guide no longer claims a multi-line method body returns its last
  expression: Wren returns only through `return` (or a single expression on the
  line as the opening `{`). It now spells out the markup nesting rules, the
  `trim`/`fromBytes` string traps, and that `Test` comes from the `-T` runner's
  prelude — never import it or check a `_tests` file with `-t`.

## 1.2.19 — 2026-11-15

### Fixed

- An inline HTML literal that ends a statement no longer swallows the newline
  after it. Since 1.2.17 the lexer skipped every whitespace character after an
  interpolated literal, so a ternary branch at the end of a line
  (`cond ? "" : <span>...</span>`) glued the next statement to it and the module
  failed with "Expect newline after statement". A newline is now skipped only
  when the next token continues the expression (a comma or a closer), which is
  where a multiline call puts it. The same rule applies to literals without
  interpolation.

## 1.2.18 — 2026-11-15

### Security

- Closed every remaining lead from the run-5/run-6/run-7 audits (see the
  roadmap): bounded the Windows TLS handshake and DNS lookup by the hop
  deadline, aligned the Windows URL splitter and `Host:` header with libcurl,
  made framework header names case-insensitive, added a configurable
  cross-origin credential strip list, reconciled session reads with the live
  cookie, framed the request message for Wren by length, indexed the temporary
  upload pool by age, escaped C1 controls in the log, made an unclosed string
  fail at the end of its line, required OpenSSL 1.1 for the password KDF, and
  verified committed `.inc` files against a regeneration.
- Releases now attest their archives with the workflow's OIDC identity, and
  `install.sh` refuses a release that publishes no `SHA256SUMS`.
- A release tag must be on `main` and match `BIALET_VERSION` before anything is
  built, and the image and release jobs sit behind a protected environment.

## 1.2.17 — 2026-11-15

### Added

- Inline HTML strings can nest the outermost tag: `<div><div>...</div></div>`
  compiles. The lexer tracks how many copies of the outermost tag name are open
  and ends the string at the close tag that matches it, instead of reporting
  `Cannot nest <div> inside <div>`. Every level must still be closed, and a
  close tag with a different name or an extra close tag is still an error.

### Fixed

- A newline after an interpolated inline HTML string no longer ends the call it
  belongs to. The whitespace after the closing tag is now skipped for the
  interpolated case too, so `Layout.render(<div>{{ x }}</div>\n, "Title")`
  compiles like the single-line form.
- Inline HTML literals that never close now say what is wrong: `Unclosed <div>:
  2 open, 1 closed (string opened on line 1).` counts the copies of the
  outermost tag, names the line the literal started on even when `{{ }}` split
  it, and names the close tag when a `</span>` does not close the tag. An extra
  close tag is one `Unexpected </div>: <div> is already closed.` instead of
  three parse errors, and an opening tag cut short by a newline reports
  `Expected '>' to close the opening <div> tag.`
- A `<` in literal text (`<p>a<b c</p>`) is text again, as it was before the
  nesting change: a tag start only counts when a `>` follows before the next
  `<`. A `{{ }}` inside the attribute list of a *nested* copy of the outermost
  tag (`<div><div style="width:{{ w }}px">`) now resumes inside that tag, so the
  literal no longer ends at the inner close tag, and a `{{ }}` whose expression
  holds a quote or a `<` (`style="{{ "</b>" }}"`, `title={{ 1 < 2 }}`) no
  longer hides that tag from the scan.
- An opening tag cut short after its name (`<div class="a"`) reports
  `Expected '>' to close the opening <div> tag.` like `<div` does, instead of
  claiming the literal was opened and never closed; a complete opening tag that
  never closes still reports `Unclosed <div>: 1 open, 0 closed`.
- A source file that ends immediately after a backslash inside a quoted or
  backtick string reported `Invalid escape character` and then read one byte
  past the end of the buffer. It stops at the end of the file and reports
  `Unterminated string.` / `Unterminated query string.`
- A quoted string literal left open now fails at the end of its line with
  `Unterminated string.` instead of swallowing every following line as string
  data and reporting at EOF. A normal string is single-line; write `\n` for a
  newline.
- A source file ending in an unterminated raw string (`"""a`) no longer steps
  past the NUL while consuming the closing quotes it never found.*
- The "inside the app root" guards for `-l`, `-d` and `--secret-key-file`
  recognised only `/` as the path separator, so on Windows — where the resolved
  path separates with `\` — a log file, database or key file placed inside the
  served tree was accepted. They now accept either separator, like the other
  containment checks already did.

## 1.2.16 — 2026-11-11

### Added

- `Util.encrypt(value, secret)` / `Util.decrypt(value, secret)`: AES-256-GCM
  with a fresh random nonce per message and a self-describing text envelope
  (`bgcm1$<iterations>$<salt>$<iv>$<ciphertext+tag>`). The secret is either a
  passphrase (PBKDF2-HMAC-SHA256, 600,000 iterations, per-message salt) or 64
  hex characters used directly as a 256-bit key. Decryption returns `null` for a
  wrong secret, a modified value, and a malformed envelope alike, and a build
  without OpenSSL 3 raises instead of falling back to something weaker.
- `Config.encrypt` / `Config.decrypt` store encrypted values in
  `BIALET_CONFIG` under a deployment key that never enters the database or the
  Wren heap. The config key name is authenticated as AAD, so a ciphertext moved
  to another key fails to decrypt instead of taking effect in the wrong place.
- `-k` / `--secret-key-file` loads that deployment key from a file outside the
  app root: 64 hex characters or a passphrase. Refused when the file is missing,
  is not a regular file, is empty, exceeds 4 KB, contains a NUL byte, or
  resolves inside the app root.
- `Secret.available` reports whether a deployment key was loaded. The key
  material itself is never exposed to Wren, so it cannot reach a template, a
  log line, or a `%(...)` interpolation.

### Security

- Core dumps are disabled at startup (`RLIMIT_CORE` set to 0 before the fork
  loop). The process holds the deployment key from `--secret-key-file` in memory
  for its entire life, so a dump produced by a fatal signal contains it in
  cleartext — and with the default `core_pattern` the file lands in the working
  directory, where the static handler serves it by its public name. Set
  `BIALET_ALLOW_CORE_DUMPS` to 1 in `src/bialet.h` (or build with
  `-DBIALET_ALLOW_CORE_DUMPS=1`) to keep dumps while debugging.

### Tests

- `tests/crypto.wren` and `tests/crypto-config.wren` cover encryption round
  trips, per-message nonces, tamper and truncation detection, forged envelopes
  (raw-key marker with a short secret, absurd iteration counts, non-hex fields,
  embedded NUL), payloads containing NUL bytes, and the config-key AAD binding.

## 1.2.15 — 2026-11-11

### Security

- A route module is no longer returned as source text when its extension is
  requested in a different case. The interpreter-vs-static decision tested the
  *requested* basename with a case-sensitive compare while the file was opened
  through a case-insensitive filesystem, so `GET /blog.WREN` on macOS or Windows
  returned `blog.wren` to the client.
- `Request.login` decodes the Basic credential in linear time and rejects a
  malformed value with 401. It built its result by appending one byte at a time,
  so a 4 KB `Authorization` header cost about half a second of the single
  worker before the credential was even compared; a truncated value raised a
  runtime error instead of answering 401.
- The session table is bounded again. The write-path sweep was paced by a Wren
  class variable, which a new VM resets on every request, so neither the
  30-day expiry nor the `maxSessions` cap ever ran. The sweep now fires from a
  per-write draw (about one write in 62), `Session.rotate()` marks the id it
  mints, and the cap evicts only ids without that marker, so an anonymous flood
  can no longer log out real users. Both sweeps delete at most 1000 rows per
  pass.
- A session expires when the whole id has been idle for 30 days. The expiry
  tested individual rows, so a login-time row older than a month ended an
  actively used session, and one principal's logout deleted other sessions'
  login rows outright. `Session.destroy()` now deletes only the caller's id.
- An operator `-l` log file that resolves inside the app root at a public name
  is refused at startup, the same way `-d` already was. Every request line,
  query string included, was downloadable.
- The Markdown inline pass no longer rescans the rest of the line for every
  unmatched `[`, so a 128 KiB body cannot burn quarter-second chunks of the
  single worker.
- `Util.hash` / `Util.verify` hash and compare the whole credential. The C KDF
  re-derived the length with `strlen`, so a password containing a NUL byte was
  stored as its prefix and a credential starting with NUL became the empty
  password.

### Fixed

- Indexing a string at a byte sequence that decodes above U+10FFFF (for example
  `0xF4 0x90 0x80 0x80`) returns the raw byte, as range slicing already did,
  instead of an empty string that raised on `char.bytes[0]`. `wrenUtf8Decode`
  also rejects a zero-length span instead of reading past it.
- The `.wren.inc` generator embeds every source line verbatim. It dropped blank
  and `//`-prefixed lines without tracking string state, so a line inside a
  multi-line literal was deleted from the shipped program; removing the filter
  also makes the embedded text match the reviewed file line for line.

### Tests

- New coverage for each item above: case-variant routing, Basic-auth decoding,
  session cap and idle expiry, logout scope, Markdown linearity, the
  length-aware KDF, string indexing above U+10FFFF and the credential decoder.

## 1.2.14 — 2026-11-11

### Fixed

- `bialet -r` now runs `Db.init` before the script, so `Config.get()`,
  `Config.set()` and `Session.new()` work instead of failing with
  "no such table". There is still no request and the app's migration is still
  not run.
- `Query.toNum` returns `0` when the result is NULL or not numeric. `MAX()` /
  `SUM()` over an empty table no longer produce a `null` that crashes on the
  next `+ 1`.
- `Date.==` and `Date.!=` are null-safe: `date == null` is `false` instead of
  raising `Null does not implement 'unix'`. Comparing a Date to a non-Date is
  likewise `false` / `true`.
- `value == null` and `value != null` no longer dispatch to a user class's
  `==` with a null operand; null equality is decided by the VM, so a class
  that reads a field from the other operand cannot crash on null.
- `Num.fromString(null)` returns `null`, the same as an unparseable string,
  instead of raising "Argument must be a string".

### Added

- `value.toString()` is accepted as an alias for the `toString` getter on
  every type, including user classes. `count()`, `keys()` and `values()` are
  still getters, and `trim` still needs its parentheses.
- `Map.get(key)` / `Map.get(key, default)` and a non-mutating `List.reverse`.
- `Date.fromUnix(seconds)` builds a Date from epoch seconds in `Date.tz`.
- `Test.textContains()` and `Test.text()` assert on visible text (tags
  stripped, whitespace collapsed) instead of raw markup.
- A bare `%` in a Wren string is a literal; only `%(` starts interpolation.

### Performance

- Identifier tokens are lexed from the source slice instead of through a
  temporary buffer. Per-request VM creation compiles the core sources, so this
  is the largest win: about 20% lower latency on the interpreter endpoints in
  the benchmark harness.
- `String.safe`, `String.trim`/`trimStart`/`trimEnd` (no arguments) and
  `String.split` are native, and `Util.secureEquals` compares bytes directly.
  Template escaping is about 35% faster, rendering about 17%, and query-heavy
  requests about 19%.
- `Query.fetch` builds column names once per result set instead of once per
  row.

## 1.2.13 — 2026-11-11

### Fixed

- A SQL statement that fails now raises a catchable Wren error instead of
  being logged and ignored. In particular, `Db.migrate` no longer records a
  version whose SQL never ran, so a broken migration can be fixed and retried
  on the next boot.
- The test client keeps a cookie jar, so a session (and its CSRF token) minted
  by one `Test.get` is the session the following `Test.post` presents. Tests
  no longer need a `test_mode` flag to exercise a CSRF-protected form.
  `Session.csrf` / `Session.csrfOk` are also available as statics, and
  `Test.csrf()` reads the token a form rendered.
- `Request.route()` no longer includes the query string. `/notes?page=2` used
  to resolve as the detail route `?page=2`, so a `.wren` route file that reads
  `Request.route(0)` answered 404 as soon as a query parameter was present.
  Pagination and filters now work on path-based routes.
- Every response carries `Connection: close`. The status line was already
  HTTP/1.1, but without the header a client was entitled to assume a
  persistent connection the server never provided. The docs now say HTTP/1.1
  with one request per connection instead of HTTP/1.0.

### Changed

- The documentation explains why Bialet embeds Wren, what that costs, and
  includes a syntax mapping for JavaScript and Python developers.
- The comparisons now cover Go and PocketBase, add the HTMX pattern, and
  correct the PHP, Express, and Flask tables: SQLite ships with PHP and
  Python, and neither framework requires an ORM or a template engine.
- A measured [performance page](docs/performance.md) publishes latency,
  throughput, startup time, and RSS for macOS arm64 and Linux arm64.
- [Deployment](docs/deployment.md) gains backup, restore, upgrade, and rollback
  sections.
- The examples page loses the redundant counter example and the decorative
  emoji and inline styles, and gains a complete authenticated inventory app
  with sessions, search, pagination, validation, and an upload.
- The login documentation used `session.login()`, which does not exist; it now
  shows `Session.rotate()` plus `session.set("user_id", ...)`.
- A [showcase page](docs/showcase.md) publishes 22 days of production traffic
  for home.dev.ar, including the scanner-heavy request mix.
- Releases publish `SHA256SUMS`, and the install script verifies the archive it
  downloads.

## 1.2.5

### Fixed

- `Request.post()` now reads the text fields of a `multipart/form-data` form.
  Before, it returned `null` for every field of a form that also uploaded a
  file, which also broke `Session.csrfOk` on those forms. The fields are
  extracted in C while the file parts are saved, so file content is never copied
  into Wren. Fields are bounded by `--max-post`.
- A multipart part with no blank line after its headers no longer swallows the
  parts that follow it. The search for the end of a part's headers is bounded by
  that part, which also removes a quadratic rescan of the body for requests made
  of many such parts.
- A file part without a `name` is no longer stored under the value of another
  header parameter.
- A `boundary` longer than 255 bytes is rejected instead of being truncated.

### Changed

- `Request.body` is an empty string for `multipart/form-data` requests. It used
  to hold the whole payload with its line breaks removed and the upload
  truncated at the first zero byte. Read the form with `Request.post()` and
  `Request.file()`. Other content types are unchanged.
- `Request.init` takes a fourth argument, `fields`. Bialet calls it, so apps are
  not affected.
- A quoted `boundary="..."` in the `Content-Type` header and escaped quotes in a
  part's `name` are now understood. Reaching the file limit (100 per request)
  no longer drops the text fields that come after it.
