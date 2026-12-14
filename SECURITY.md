# Security Policy

Bialet is an HTTP server that runs untrusted input through a C request parser,
a Wren VM, and SQLite. It also holds the `--secret-key-file` deployment key in
memory for the life of the process. Bugs in either area are worth reporting
privately.

## Reporting a Vulnerability

Use GitHub's private vulnerability reporting:

<https://github.com/bialet/bialet/security/advisories/new>

Do not open a public issue, and do not post a working exploit before a fix is
released.

Include what you have:

- Affected version (`bialet -v` prints it) and platform
- The smallest app or request that reproduces the problem
- What you expected and what happened
- Whether the process crashed, returned wrong data, or read or wrote a file it
  should not have

You will get an acknowledgement within a few days. This is a single-maintainer
project, so the fix ships when it is ready rather than on a contractual
timeline; the advisory is published with the release that contains the fix.

## Supported Versions

Only the latest release receives security fixes. The `1.x` line is the
supported line; older releases are not backported.

## Scope

In scope:

- Request parsing and HTTP framing in `src/server.c`, `src/http_call.c`
- Path resolution and static file serving, including traversal and symlink
  escapes from the app root (`realpath` checks)
- The Wren bindings in `src/bialet_wren.c`: sandbox escapes, host function
  abuse, memory safety in the VM glue
- SQLite integration and query binding in `src/bialet_wren.c`,
  `src/wren_core.c`, `src/wren_core.wren` and `src/bialet.wren`
- TLS handling in `src/http_call.c` (the POSIX libcurl path and the Windows
  socket/TLS path)
- Leakage of the secret key, or of any file the app root does not serve
- Crashes reachable from a request (plain DoS by volume is not in scope)

Out of scope:

- The app author's own Wren code: an app that passes user input to SQL or
  writes it into HTML unescaped is the app's bug, not the framework's. See
  [Security](https://bialet.dev/security.html).
- Anything that requires the attacker to control the server's configuration,
  filesystem, or environment
- Missing hardening headers, TLS configuration, or deployment choices
  documented as the operator's responsibility
- The output of `bialet -r`, `-t`, or `-T`, which run code the operator
  supplies locally

## What Is Already Deliberate

These are design decisions, not vulnerabilities:

- On Linux, apps run in a child process confined by `RLIMIT_AS` (128 MB by
  default) and `RLIMIT_CPU`; macOS enforces the CPU limit only, and Windows has
  no supervisor and no limit
- Core dumps are disabled by default (`RLIMIT_CORE` is set to 0), because a
  dump would contain the in-memory secret key; `BIALET_ALLOW_CORE_DUMPS`
  exists for local debugging and must not be shipped
- Files whose name starts with `_` or `.` are never served
- Generated SQL goes through prepared statements with `?` placeholders; the
  framework never interpolates values into a query string

## For Contributors

If you change anything in the paths above, say so in the pull request and add a
test that fails without the fix. Security-relevant invariants are documented in
`AGENTS.md`.
