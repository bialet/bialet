# Roadmap

Bialet is stable for personal use. Items under *Priority* are real
dependencies of deployments that run on it and take priority. The rest are
ideas I may revisit if interest returns, but no promises.

## Priority

- [x] **Expose upload and SQLite limits as startup config** — `-u /
      --max-upload-size` (bytes or K/M/G suffix; default 4 MB), `-f /
      --foreign-keys` (on/off), and `-s / --synchronous` (off/normal/full/
      extra). The upload cap is clamped at startup to what the request-body
      cap (`-b` / `-m`) can actually deliver, so rejection logs state a
      reachable limit; docs updated to match (default effective upload is ~120
      KB until `-b` and `-m` are raised).
- [x] **Whole-tree validation** — `-t` now accepts a directory and compiles
      every `.wren` under it (`bialet -t .`, `bialet check [dir]`), each in its
      own VM, exiting `0`/`1`. The walk includes `_` files (`_app/`,
      `_migration.wren`, `_tests/`), skips dot-directories and symlinks, and
      names the failing file. A directory target is its own app root, so a
      deploy hook can run `bialet check /www/app` from any working directory.
      SQL parsing uses an in-memory database: a check never opens, creates, or
      purges the app's `_db.sqlite3`, and cannot follow a tree-controlled
      `_db.sqlite3` symlink to another database. Validation and tests now both
      run from the command line (`check`, `-T`); `init` is the only piece of
      that trio still missing (see below).
- [x] **Hidden health endpoint** — `/_health` returns version, uptime, and DB
      status as JSON (`200`, or `503` when `SELECT 1` fails). It is answered
      only to a direct loopback request whose `Host` is also loopback
      (`127.0.0.0/8` or `localhost`), so a DNS-rebinding page cannot read it
      through a local browser. Everyone else gets the normal `403` for a
      `_`-prefixed path, and a request carrying a forwarding header
      (`X-Real-IP`, `Forwarded`, `Via`, any `X-Forwarded-*`) is treated as
      proxied and refused too. Local health polls are not written to the
      request log.

## Editors/IDE Support

The editor plugins live outside this repository, in
[`bialet/bialet.vim`](https://github.com/bialet/bialet.vim): the VS Code
extension ships from there to the marketplace (syntax JSON and
language-configuration), and Vim/Neovim get ftdetect and syntax. Sublime Text
(`.sublime-syntax`, `.tmPreferences`) and JetBrains are tracked in that repo
too, so nothing here is blocked on them. The language server those plugins
would eventually drive is the LSP item below.

See [Editor Support](docs/editor-support.md).

## On my radar

- [x] **Per-request access logs** — `-l` writes one line per served request
      after the response: method, escaped target, `status=`, `bytes=` (response
      body bytes actually written, never headers) and `duration_ms=` (accept to
      final write). Local health and live-reload polls stay unlogged, and the
      400/413 rejections that happen before a parsed request are logged from the
      raw request line.
- [ ] **Optional on-disk file storage** — a flag to store uploads on disk
      (under the app's data dir, outside the code release) instead of only as
      DB blobs. Large files currently inflate the database, backups, and the
      disk quota all at once.
- [x] **`bialet init`** — `bialet init [dir]` writes `index.wren` and a
      passing `_tests/index.wren`, creating the directory chain. The same
      command gives `check` and `-T` a starting point; a directory that already
      has either file is refused, and no `_db.sqlite3` is created.
- [ ] **Admin dashboard** — External lib UI for browsing the database and
      viewing logs
- [ ] **Data filtering lib** — External lib for query sanitization and type-safe
      filtering utilities
- [ ] **i18n / localization** — Translation helpers and locale-aware formatting
- [ ] **LSP support** — Language Server Protocol implementation with
      autocomplete, go-to-definition, and diagnostics for VS Code
- [ ] **HTTP Client - Multipart / file uploads** — no way to send files or
      `multipart/form-data` to an external API.
- [x] **HTTP Client - Response cookies / cookie jar: per-host scoping** — the
      jar is process-wide and sends cookies regardless of domain; scope by host
      and honor `Domain`/`Path`/`Secure` attributes.
- [x] **Query params silently drop non-primitive values** — `queryPrepare`
      only binds `null`/`bool`/`num`/`string` params; any other value (e.g. an
      `HtmlNode`) is skipped, shifting every later column left and silently
      corrupting the row. Stringify non-primitive params (via `toString`) or
      error loudly instead of dropping them.
- [ ] **Cron ticks hold the run lock across outbound I/O** — `cron_run()`
      holds `run_mutex` for the whole tick, `Http` calls included, and
      `atfork_prepare()` waits on that same mutex. A tick in flight when the
      HTTP worker dies therefore delays the fork that replaces it by the
      tick's duration — minutes when a job verifies several unresponsive
      hosts at the default 20 s timeout. 1.2.30 removed the startup stall
      (the cron thread now starts after the worker reports ready) and logs a
      wait over 100 ms, but the lock itself is still held across network I/O.
      Narrowing it to the `bialet_run_discard()` call is not enough, because
      that is where the user code runs: the real fixes are running ticks in
      their own process or releasing the lock around `Http`.

## Security follow-ups

Confirmed findings from the run-5/run-6 audits shipped in 1.2.9 and 1.2.10. The
six run-7 findings ship in 1.2.15: a case-variant `.wren` URL returned route
source instead of executing it, `Request.login` base64-decoded the credential
quadratically (one 4 KB header ≈ 0.5 s of the single worker), the session-table
sweep was gated on per-request VM state and never ran, an `-l` log file inside
the app root was downloadable, the Markdown inline pass was quadratic in
unmatched `[`, and password hashing truncated the credential at the first NUL.
All of the leads below are closed. The notes stay for the record.

- [x] **Win32 TLS handshake deadline** — `SSL_connect` is bounded per socket
      read, not as a whole: a peer that drips one byte per interval can hold the
      single worker far past the hop budget. Needs a non-blocking handshake loop
      (or an out-of-band cancellation channel).
- [x] **Uncancellable DNS on Windows** — `getaddrinfo` has no timeout and cannot
      be interrupted; the hop budget now detects an overrun but cannot abort the
      resolver. Move resolution off the request thread or bound it externally.
- [x] **Win32 URL parser parity** — `parse_url` ends the authority only at `/`
      or `:`, so a query-only URL, IPv6 literal, uppercase scheme, trailing dot
      or non-default port fails differently from `Http.urlScope_`/libcurl
      (`Host:` omits the port). Align the splitter and strip the fragment from
      the initial URL. The port omission is confirmed: `build_request` formats
      `Host: %s` from `url->host` only, so a call to a vhost-routed listener on
      a non-default port presents the wrong authority on Windows while the
      POSIX path lets libcurl write the full one.
- [x] **Case-insensitive framework headers** — a caller spelling
      `content-type`/`authorization` non-canonically gets duplicate header
      lines, and the Win32 transport can emit two `Authorization` lines; use one
      case-insensitive lookup and replace instead of append.
- [x] **Configurable credential strip list** — cross-origin redirects drop only
      `Authorization` and `Cookie`; a caller-supplied `Proxy-Authorization` (or
      custom auth header) still follows the hop. Offer an opt-in strip list.
- [x] **Document `Session.rotate()`** — the login example never calls it, and
      the session id is client-adoptable, so an app that follows the docs stays
      fixation-vulnerable. Call it in the example and state that it must precede
      any authenticated write. The adoption is confirmed: any shape-valid
      `BIALETSESSID` is kept verbatim with no re-mint, and the CSRF token is
      stored under the same id, so an app that skips `rotate()` hands the
      planter a valid token too.
- [x] **Session read-side staleness** — after `rotate()`/`destroy()` an existing
      `Session` still serves its constructor snapshot from `get()`/`id` until
      the next `set()`. Reconcile with the live cookie or document the window.
- [x] **Length-bounded header map** — the non-multipart request is handed to
      Wren with `wrenSetSlotString`, which truncates at an embedded NUL; use
      `wrenSetSlotBytes` with the framed length on both paths.
- [x] **Index the upload pool for eviction** — eviction sorts up to 4096 rows
      per deleted row (~1.7 ms each); an `(isTemp, createdAt, id)` index makes it
      O(log n) and removes a per-request cost multiplier.
- [x] **Temporary upload ids are not durable** — a temp id is readable only
      inside the request that uploaded it; document that persistence needs
      `save()`.
- [x] **Session eviction has no owner scope** — the `maxSessions` cap evicts
      the ids with the oldest `MAX(updatedAt)`, and the table carries no owner
      or authenticated marker, so an anonymous client that writes a fresh id per
      request evicts real users' sessions once the cap is reached and can force
      a global logout. Refuse new pre-auth rows at the cap, or record which ids
      were ever authenticated and evict only never-authenticated ones.
- [x] **Escape C1 controls in the log** — `log_escape` covers C0 and DEL only,
      so 0x80–0x9F (CSI, OSC, ST, NEL) and their UTF-8 forms reach the operator
      log raw while the function's own comment promises every control byte is
      made inert. Confirm what the log consumer does with them, and escape the
      range either way.
- [x] **Report an unterminated string literal** — `readString` has no newline
      case, so a quoted literal left open silently swallows the rest of the file
      as string data instead of failing with "Unterminated string". This is also
      what makes the `.inc` generator's line filtering only conditionally safe.
- [x] **Compare a committed `.inc` with a regeneration** — a clean build always
      regenerates the embedded module text, so releases are safe, but `make`
      after a successful build reports a hand-edited `.inc` as up to date and
      compiles it. Add a `cmp` of a fresh regeneration in the pre-commit hook or
      CI.
- [x] **Make the password KDF a hard build requirement** — `OPENSSL_OK` demands
      3.0 while `HAVE_SSL` accepts any OpenSSL, and every API the PBKDF2 path
      needs exists in 1.1.x, so a 1.1 build silently stores a 32-bit salted
      DJB2 digest and cannot verify a `pbkdf2$` row at all. Widen the gate to
      1.1 or fail the build with a clear message.
- [x] **Sign the release, or anchor the checksum outside it** — `install.sh`
      verifies the archive against `SHA256SUMS` fetched from the same release,
      and a missing checksum is only a warning, so the check catches corruption
      but not an actor who can publish. Add a signature or attestation (or a
      digest in an independent channel) and make its absence fatal.
- [x] **Guard the release trigger** — `release.yml` runs on any pushed `v*` tag
      with no protected environment, repoints `docker:latest` in parallel with
      the build jobs, and only asserts `BIALET_VERSION` in the PPA job after the
      release and the image are already published. Require the tag to be on
      `main`, check the version before publishing, and gate the job behind an
      environment.
- [x] **Never interpolate a ref name into `run:`** — `release.yml` and `ppa.yml`
      build shell text from `${{ github.ref_name }}` / `${{ inputs.tag }}`, so a
      tag containing a quote and `$(…)` is shell code in the steps holding the
      Homebrew deploy key and the PPA signing key. Use the `env:` form the
      Docker job already uses.

## Someday maybe

- [x] **Official "hosted" deployment recipe** — `docs/hosted-deployment.md`
      assembles the pattern end to end: immutable release root, external DB via
      `-d`, `umask 0077`, a hardened systemd unit, the proxy block, a
      health-gated atomic swap, backups and rollback. `deployment.md` stays the
      per-piece reference.
- [x] **Multi-line block bodies in templates** — an HTML body may start on the
      line after `{`, so the natural multi-line `map` renders instead of
      failing with a cascade of "Expect newline after statement" errors. A code
      body that starts there is still a statement body whose value is
      discarded; inside `{{ }}` the compiler warns once per file, while outside
      a template it stays silent (Cron and migrations return `null` by design).
- [ ] **WebAssembly target** — Compile Bialet apps to Wasm for edge deployment
- [ ] **MySQL and PostgreSQL support** — Optional alternative database backend
- [ ] **HTTPS / TLS support** — Native TLS in the server binary (no reverse
      proxy needed for basic deployments)

## How to Contribute

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and guidelines.

Feature requests and feedback are welcome. Open an issue with the "enhancement"
label on [GitHub Issues](https://github.com/bialet/bialet/issues).
