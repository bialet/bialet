---
orphan: true
---

# Internals

This page describes how Bialet works inside. It is written for whoever maintains
the framework next, not for someone writing an app. If you are here to build a
site, start with [Quick start](quickstart.md).

Every claim below comes from the source. File and line references point at the
code that owns the behavior, so you can check it and update it when the code
moves.

## Process model

Bialet runs one supervisor process and one HTTP worker. There is no thread pool
and no fork per request.

`main()` sets up signals, loads the secret key, runs `bialet_init()`, then
enters the supervisor loop at `src/main.c:1124`. Each iteration creates a pipe,
forks a worker, and waits.

The worker closes the read end, reopens the database (`src/main.c:1137`), turns
on the warm VM path (`:1146`), applies the resource limits (`:1154`), writes one
byte to the pipe, then loops on `server_poll()` (`:1167`).

The supervisor treats the pipe byte as the readiness signal. A worker that dies
before writing it is a startup failure, so the restart backs off 2, 4, 8, 16,
then 30 seconds (`:1226`). A worker that dies after writing it restarts at once
(`:1223`). The supervisor never gives up.

The accept loop is `server_poll()` in `src/server.c:2422`. It polls one
listener, accepts one connection, and handles it synchronously. Concurrency is
exactly one request at a time, per process.

Every response carries `Connection: close` (`src/server.c:1348`). There is no
keep-alive, no pipelining, and no chunked encoding.

Threads exist only in the supervisor: the cron thread (`src/main.c:1192`) and
the directory watcher thread (`:1101`). The HTTP worker uses no threads.

Windows has no `fork()`, so serving, cron, and the watcher share one process
(`src/main.c:1252`). There is no supervisor there and no restart after a crash.

## The Wren VM and the warm path

A VM is created per request and destroyed per request. Nothing is reused between
requests except the pieces listed below.

`bialet_run_file()` (`src/bialet_wren.c:1949`) builds a VM, or consumes a
pre-booted one. Boot means: `wrenNewVM` (`:1900`), replay the cached core module
(`src/wren_core.c:3581`), replay the cached framework module (`:3797`), bind the
primitives, then interpret `Response.init` and `Date.init`
(`src/bialet_wren.c:73`).

The compiled core and framework modules live in a process-global cache
(`src/bytecode_cache.c:97`). The blobs are replayed into each new VM instead of
recompiled. A blob version and `WREN_VERSION_NUMBER` stamp invalidate the cache
when either side changes (`:1064`).

The warm path (`src/bialet_wren.c:1872`) pre-boots the next VM before the
current request finishes. It skips VM creation, module replay, primitive
binding, and the boot snippet. Measured in the comments there: about 0.45 ms to
boot, 0.30 ms to tear down, against 0.04 ms of handler code.

It does not skip `Request.init` or compiling the handler. A VM never serves two
requests (`:1881`).

`retire_vm()` (`:1916`) frees the spent VM after the response is written, then
`bialet_vm_after_response()` (`:1932`) boots the next one. That call happens in
`handle_client` after `write_response()` (`src/server.c:2410`).

Warm VMs are for the HTTP worker only (`:1886`). `-T`, `-r`, cron, and
migrations get a cold VM.

## A request, step by step

1. Read. `handle_client` (`src/server.c:1759`) reads headers into a 16 KiB
   stack buffer under a deadline. The ceiling is fixed, not `BUFSIZ * 4`: that
   made it 4 KiB on macOS and musl and 32 KiB on glibc, so the same release
   refused a routine 5 KiB cookie header on two of its five targets. A header
   block that does not fit is a 431 after the unread bytes are drained, so the
   response is not replaced by a TCP reset. A malformed or incomplete header
   block is a 400, and duplicate `Content-Length` or any `Transfer-Encoding` is
   a 400. An oversized body drains and returns 413. `Expect: 100-continue` gets
   its interim response before the body is read.
2. Parse. `parse_request()` (`:1274`) fills `HttpMessage` with the raw framed
   message, method, and URI. The `headers` member exists but is never populated
   (`src/server.h:29`); nothing reads it.
3. Fixed endpoints. The embedded favicon, `/_health`, and `/_livereload` answer
   before routing (`:1978`).
4. Resolve. The path is the app root plus the URI path. Probe order:
   `path.wren`, then `index.wren` or `index.html` in a directory, then the
   deepest `folder.wren` walking up the URL segments, then the welcome page,
   then static bytes (`:2179` to `:2301`).
5. Guard. In order: forbidden `_` and `.` components (`:2034`), origin-form
   URI only (`:2066`), root-prefix containment (`:2118`), literal `..` refusal
   (`:2141`), and a re-check on every synthesized `.wren` name (`:2183`).
6. Dispatch. A final `.wren` component goes to `bialet_run_file()` (`:2360`).
   Anything else is served as a file with a content type from
   `get_content_type()` (`:2400`).
7. Run. `Request.init` gets the message, the matched route prefix, uploaded
   files, and fields (`src/bialet_wren.c:1986`). The handler compiles and runs
   (`:2079`). Status, headers, and body come back from `Response` (`:2094`).
8. Write. `write_response()` (`src/server.c:1314`) emits the status line,
   headers, `Connection: close`, and `Content-Length` in one `writev` (`:520`),
   then closes (`:1374`).

The hot static path does no per-request `realpath`. Containment is structural:
`open_fd_beneath_root()` (`:1455`) walks path components from a cached root
descriptor with `O_NOFOLLOW` (`:1438`). `realpath` appears at startup, in the
custom error pages (`:2502`), in the module loader
(`src/bialet_wren.c:789`), and in the database path checks (`:3896`).

## SQLite

One connection per process, a global `sqlite3*` (`src/bialet_wren.c:83`). A
forked child must not share the parent's handle, so `bialet_reopen_db()`
(`:4020`) closes and reopens it. The HTTP worker does this before serving
(`src/main.c:1137`), as does each cron child (`:244`) and each test worker.

Pragmas are applied on open and after every reopen (`src/bialet_wren.c:3751`):
`foreign_keys` on, `synchronous` NORMAL, WAL only with `-w`, a 64 MB journal
limit, 128 MB mmap, a 10 MB cache, and a 5 second busy timeout (`:3775`).

The database file is forced to mode 0600, and startup refuses a database whose
real path is a public name inside the app root (`:3782`).

Migrations run in the supervisor, not the worker (`src/main.c:141`). The
migration file is `_migration.wren` or `_app/migration.wren`, run through
`bialet_run("migration", code, NULL)`. With no migration file, `Db.init` creates
the schema (`:165`).

The ledger is `BIALET_MIGRATIONS (version, hash, createdAt)`
(`src/bialet.wren:1117`). `Db.migrate` takes `BEGIN IMMEDIATE`, re-checks the
row under the lock, runs, inserts, and commits (`:1176`). A changed hash on an
applied migration warns and does not re-run (`:1278`).

A failed startup migration is fatal: the process logs the diagnostics and exits
instead of serving against a partially migrated schema. A failure during a
file-watch reload is not fatal, because the process is already serving with the
previous code and schema. Under `-T` the same failure fails the run.

## Limits and the sandbox

Limits apply in the forked worker only, never in the supervisor
(`src/main.c:1154`). Defaults: 128 MB soft and 256 MB hard address space, 3600
and 7200 seconds of CPU (`:707`). Zero means no limit, and both are clamped to
the inherited hard limit so `setrlimit` cannot fail in a loop (`:574`, `:601`).

`RLIMIT_AS` is Linux only (`:1154`). On macOS it is skipped with a warning
(`:1109`). Windows applies neither limit.

There is no status code for exceeding a limit. A CPU overrun kills the worker
with `SIGXCPU` or `SIGKILL`. A failed allocation either exits through
`safe_malloc` (`src/utils.c:29`) or crashes. Either way the client sees a closed
connection and the supervisor restarts the worker.

Request size is what produces a status: 413 (`src/server.c:1893`), with the body
cap derived from the memory limit (`src/main.c:807`), and 431 for a header block
over 16 KiB. Cron ticks get the same `-m/-M/-c/-C` limits as the HTTP worker;
before that, a looping job ran with no limit at all.

## The secret key

The key loads before `bialet_init()` (`src/main.c:919`), so migrations, `-r`,
and every request can use it. `secret_key_load()` (`src/secret.c:61`) requires a
regular file outside the app root, at most 4096 bytes, with no NUL byte, opened
with `O_NOFOLLOW` and re-checked after opening.

It lives in a static buffer (`src/secret.c:30`), never in `BialetConfig`
(`src/bialet.h:120`), and an `atexit` handler wipes it (`:54`).

Only `Config.encrypt` and `Config.decrypt` use it, through AES-256-GCM with the
config key name as associated data (`src/hash.c:536`). The key never becomes a
Wren string (`src/wren_core.c:1704`).

Cookies, sessions, and CSRF do not use it. A session id is
`Util.randomString(40)` (`src/bialet.wren:466`), validated by charset and length
only, and stored in `BIALET_SESSION`. A CSRF token is `Util.randomString(60)`
compared with `Util.secureEquals` (`:552`). No HMAC signs either value.

## Reload

The supervisor starts the watcher after the listener is up, unless `--no-watch`
(`src/main.c:1101`). The backend is inotify on Linux, FSEvents on macOS, and
Win32 on Windows (`src/dmon.h:184`).

On a change, `dmon_callback` (`src/main.c:446`) bumps the live-reload version and
calls `trigger_reload_files()` for `.wren` files. That function re-runs
migrations and reinstalls cron, debounced by three seconds (`:386`). The
migration and cron files themselves are handled immediately (`:394`).

Nothing restarts the process on a file change. A `.wren` edit is picked up by
the next request, because a VM is built per request. A change to a framework
`.wren` file inside the binary needs a rebuild.

## Cron

Tasks live in `_cron.wren` or `_app/cron.wren` (`src/main.c:80`). On POSIX each
tick forks a child, which reopens the database, runs the whole file, and exits
(`:226`). The supervisor reaps it (`:250`).

There is no scheduler table. The file is re-interpreted every tick, and each
`Cron.at` or `Cron.every` call decides from `Date.now` whether to fire
(`src/bialet.wren:1866`).

Ticks align to the wall clock, 60 seconds by default (`src/main.c:286`).
`BIALET_CRON_TICK_SECONDS` lowers it for tests.

## Errors

A compile or runtime failure sets the error at `src/bialet_wren.c:2260`. With
`show_errors` on, the page renders the captured error text, escaped, with a 500
and `no-store` (`src/show_errors.c:156`). That flag comes from `dev` or from
`BIALET_SHOW_ERRORS` in the database.

In production, `custom_error()` (`src/server.c:2485`) tries `<status>.wren`,
then `<status>.html`, then the built-in body from `src/bialet.h:257`. Handlers
opt into that fallback with `Response.useErrorFallback`.

## Central structs

- `BialetConfig` (`src/bialet.h:83`): all runtime configuration, including the
  root, limits, database path, ignore list, and the secret key file path.
- `BialetResponse` (`:162`): status, header block, body, length, and ownership
  flags.
- `BialetQuery`, `BialetQueryResult`, `BialetQueryRow` (`:173`): one prepared
  query, its parameters, and its materialized rows.
- `HttpMessage` (`src/server.h:27`): the parsed request. Its `headers` member is
  vestigial.
- `BialetCliOptions` (`src/cli.h:29`): what the argument parser decided.
- `WrenVM` (`src/wren_vm.h:29`): VM state, plus the two Bialet additions.

The objects an app sees (`Request`, `Response`, `Session`, `Cookie`, `HtmlNode`)
are Wren classes in `src/bialet.wren`, not C structs. Only the call surface is
C.

## Build-time switches

- `HAVE_SSL`: OpenSSL found at build time. On, passwords use PBKDF2-HMAC-SHA256
  with 600k iterations (`src/hash.c:342`) and encryption works. Off, passwords
  fall back to a legacy 32-bit hash and `Config.encrypt` errors.
- `BIALET_ALLOW_CORE_DUMPS`: default 0. Core dumps stay disabled because the
  process holds the deployment key.
- `MIMALLOC=1`: link-line only, no `#ifdef`. It changes speed, not behavior.
- `BIALET_SHA256_PORTABLE`: force the portable digest even with OpenSSL.
- `CACHE_LINES_ARE_LE32`: fast path when replaying cached blobs.
- `_WIN32`: no supervisor, no `fork()`, cron in-process, reload deferred to the
  main loop.

## Invariants a change must not break

1. The secret key never reaches a core dump, a log, or a Wren string.
2. The database file is never served, and never has a public name inside the app
   root.
3. Path containment is structural, not string-prefix based. Use
   `open_fd_beneath_root()`.
4. A child never shares the parent's SQLite handle.
5. A response carries `Connection: close`, and the worker handles one request at
   a time.
6. A VM never serves two requests.
7. A failed startup migration is fatal. A failure on a file-watch reload keeps
   the previous files serving.

## Known rough edges

- `HttpMessage.headers` is declared and never filled.
- A failed startup migration exits the process; there is no flag to serve
  anyway.
- Windows has no supervisor, so a crash takes the server down.
- The migration hash check warns instead of refusing a changed migration.
