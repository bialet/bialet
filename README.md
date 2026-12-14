# 🚲 [Bialet](https://bialet.dev)

<p align="center">
  <a href="https://bialet.dev">
    <img src="docs/_static/logo.png" alt="" width="200" />
  </a>
</p>
<p align="center">
  <strong>Small on purpose.</strong><br />
  It should have stayed this simple.
</p>
<p align="center">
  One executable: an HTTP server, SQLite, and the Wren scripting language.<br />
  Build data-driven web apps from <code>.wren</code> files. No package manager,<br />
  no YAML, no separate database server, no build step. The Linux x86_64<br />
  binary is 3.7 MB.
</p>
<p align="center">
  In development since 2023 &middot; running in production at
  <a href="https://home.dev.ar/">home.dev.ar</a>
</p>

<p align="center">
  <a href="https://github.com/bialet/bialet/releases">
      <img src="https://img.shields.io/github/v/release/bialet/bialet?color=%237c3aed&label=version" alt="Version">
  </a>
  <a href="https://github.com/bialet/bialet/blob/main/LICENSE">
      <img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License">
  </a>
  <a href="https://github.com/bialet/bialet/stargazers">
      <img src="https://img.shields.io/github/stars/bialet/bialet?style=social" alt="Stars">
  </a>
</p>

A whole app in three files.

`_migration.wren` creates the table on first start:

```wren
Db.migrate("init", `
  CREATE TABLE messages (
    text TEXT,
    created_at DATETIME
  )
`)
```

`index.wren` renders `/`:

```wren
var messages = `
  SELECT * FROM messages ORDER BY created_at ASC
`.fetch

return <main>
  <h1>Bialet Guestbook</h1>
  <form method="post" action="/message">
    <input name="msg" placeholder="Write a message...">
    <button>Submit</button>
  </form>
  <hr>
  <ul>
    {{ messages.map {|m| <li>{{ m["text"] }}</li> } }}
  </ul>
</main>
```

`message.wren` handles the POST at `/message`:

```wren
if (Request.isPost) {
  var msg = Request.post("msg")
  if (msg) {
    `INSERT INTO messages VALUES (?, CURRENT_TIME)`.query(msg)
    return <main>
      <p>Messaged <b>{{ msg }}</b> saved!</p>
      <p><a href="/">Show messages</a></p>
    </main>
  }
}
return Response.redirect("/")
```

The filename is the route. Three files, three jobs, no router.

Bialet integrates the object-oriented [Wren language](https://wren.io) with an
HTTP server and a built-in SQLite database, in a single binary. There are no
configuration files, no service to run, and no build step. The Linux archives
link the platform libraries (glibc, libsqlite3, libcurl, OpenSSL), and the
`-musl` archive is fully static; see
[Installation](docs/installation.md). Routes follow
the filesystem: each `.wren` file is a handler that returns a response body.
Bialet is written in C17 and runs on Linux, macOS, and Windows.

## Install

On Debian and Ubuntu, install it from the PPA:

```bash
sudo add-apt-repository ppa:bialet/bialet
sudo apt update
sudo apt install bialet
```

Prebuilt binaries and an install script cover macOS ARM, Ubuntu x86_64, Ubuntu
ARM64, and Alpine x86_64.

```bash
curl -fsSL https://get.bialet.dev | sh
```

To read the script before running it:

```bash
curl -fsSL https://get.bialet.dev -o install.sh
less install.sh
sh install.sh
```

Other options: [Homebrew, Docker, and release
archives](https://bialet.dev/installation.html). On Windows, run
`winget install Bialet.Bialet` or use the Scoop bucket `bialet/scoop-bialet`.
You can also download the `.zip` from the [latest
release](https://github.com/bialet/bialet/releases/latest).

## Quickstart

Build a small poll app with the
[getting started documentation](https://bialet.dev/getting-started.html).

### Linux or macOS

```bash
cd /path/to/project
bialet dev
```

### Windows

Copy `bialet.exe` into your project folder and double-click it.

Double-clicking `bialet.exe` in File Explorer starts it in dev mode. That means
live reload, in-browser error display, and the browser opens automatically. Run
it from a terminal to start without dev mode.

## Tradeoffs

Small has limits. These are the ones that come with Bialet:

- **One worker per process, with instant queueing.** Each worker serves requests
  sequentially. For parallel concurrency on a multi-core server, start several
  local instances behind Caddy or nginx. See
  [Deployment](https://bialet.dev/deployment.html).
- **HTTP/1.1, one request per connection, no native TLS.** Every response
  carries `Connection: close`, so there is no keep-alive. Put nginx, Apache, or
  Caddy in front for HTTPS, HTTP/2, rate limiting, and request buffering. See
  [Deployment](https://bialet.dev/deployment.html).
- **SQLite is the database.** One SQLite file (`_db.sqlite3` by default) and no
  external database server. `-w` turns on WAL mode.
- **Wren only, basic tooling.** You write apps in Wren. The [VS Code and Vim
  plugins](https://bialet.dev/editor-support.html) highlight syntax. Autocomplete
  and an LSP are on the roadmap.
- **No package registry.** External modules come from GitHub paths. There is no
  package format, manifest, or build step. See [External
  Modules](https://bialet.dev/external-modules.html).
- **No WebSockets.** Request and response only. Use polling or an external
  service for realtime features.

## Status

Bialet has been in development since 2023 and runs in production at
[home.dev.ar](https://home.dev.ar/). One developer maintains it, with no
commercial support or SLA. Bugs go to
[GitHub Issues](https://github.com/bialet/bialet/issues). Questions go to
[GitHub Discussions](https://github.com/bialet/bialet/discussions). Planned
work is in [ROADMAP.md](ROADMAP.md).

## Build from source

Install the build dependencies for your OS, then run `make`:

**Debian / Ubuntu:**

```bash
sudo apt install -y build-essential libsqlite3-dev libcurl4-openssl-dev libssl-dev
```

**Fedora / RHEL / CentOS:**

```bash
sudo dnf install -y gcc make sqlite-devel libcurl-devel openssl-devel
```

**Arch Linux:**

```bash
sudo pacman -S --needed base-devel sqlite curl openssl
```

**macOS:**

```bash
brew install sqlite3 curl openssl pkg-config
```

Build and install:

```bash
make               # compiles to ./build/bialet
make check         # runs the test suite
make install       # copies the binary to ~/.local/bin
```

You need a C17 compiler, `make`, `git`, and development headers for SQLite,
libcurl, and OpenSSL. See
[CONTRIBUTING.md](CONTRIBUTING.md#prerequisites) for other distributions,
cross-compiling (including Windows), the full list of `make` targets, and the
development workflow.

### Optional: mimalloc

`make MIMALLOC=1` links [mimalloc](https://github.com/microsoft/mimalloc)
instead of the C library allocator. Bialet allocates heavily on every request:
compiled strings, query rows, rendered page buffers. On a small VPS the
allocator alone accounted for roughly a third of the sampled CPU time. That
makes mimalloc one of the few dependencies that pays for its weight:

| `mixed` workload, 1 site, 5×10 s, 4 connections | median rps | p50 | p90 |
| --- | ---: | ---: | ---: |
| default (glibc malloc) | 123.5 | 29.6 ms | 105.9 ms |
| `MIMALLOC=1` | 164.1 | 21.7 ms | 106.2 ms |

The numbers come from the project's 2-core reference box, with the load client
on the same host. Treat them as a ratio, not a promise. Official Linux release
binaries and the Debian/Ubuntu package already enable mimalloc. macOS and
Windows releases do not. A source build needs the mimalloc library
(`libmimalloc-dev` on Debian/Ubuntu, `mimalloc-devel` on Fedora). It stays
opt-in: a plain `make` pulls in no extra dependency and no allocator is
vendored. The build uses `pkg-config libmimalloc` when it exists, and falls back
to `-lmimalloc`. `make MIMALLOC=1` relinks an existing build. Leave the variable
out to return to the default allocator. `make static MIMALLOC=1` links the
static archive, which is how the release builds do it.

mimalloc 3.x reserves roughly a gigabyte of address space up front. That does
not fit the default 128 MB `-m` budget an HTTP child is confined to, so use the
2.x line. The releases link 2.5.3.

## Development

Run the freshly built binary against an app directory. The last positional
argument is the app root, and it defaults to the current directory:

```bash
./build/bialet /path/to/dev-app
```

### Command-line options

```
Usage: bialet [options] [dev] [root_dir]
```

Every option has a short form and a long form. Values accept `--option value`
or `--option=value`.

| Option                                  | Description                                    |
| --------------------------------------- | ---------------------------------------------- |
| `-h`, `--host`                          | Host to bind (default `127.0.0.1`)             |
| `-p`, `--port`                          | Port to listen on                              |
| `-l`, `--log`                           | Write logs to a file (disables colored output) |
| `-d`, `--db`                            | SQLite database file (default `_db.sqlite3`)   |
| `-w`, `--wal`                           | Enable SQLite WAL mode                         |
| `-i`, `--ignore`                        | Glob of files to ignore (default `LICENSE*,*.json,*.yml,*.yaml,*.exe`) |
| `-m`, `--mem-soft` / `-M`, `--mem-hard` | Memory soft / hard limit in MB                 |
| `-c`, `--cpu-soft` / `-C`, `--cpu-hard` | CPU time soft / hard limit in seconds          |
| `-r`, `--run`                           | Run an inline Wren snippet and exit            |
| `-t`, `--validate`                      | Validate the syntax of a `.wren` file          |
| `-T`, `--tests`                         | Run the test suite                             |
| `-v`, `--version`                       | Print the version and exit                     |
| `-H`, `--help`                          | Print the help and exit                        |
| `dev`                                   | Live reload, error display, browser auto-open  |
| `root_dir`                              | App directory to serve (default `.`)           |

Read more on [the usage documentation](https://bialet.dev/usage.html).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup and
[the docs style guide](docs/STYLE.md) for the writing rules.

## Roadmap

See [ROADMAP.md](ROADMAP.md) for planned features and improvements.

## License

Bialet is released under the MIT license. You can use, modify, and distribute
it with few restrictions. The embedded Wren runtime and the linked libraries
carry their own notices; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Credits

Bialet incorporates the work of several open-source projects and contributors.
Thanks to:

- The [Wren programming language](https://wren.io), for a small and fast VM
  that links into the same binary.
- [PureFox48](https://github.com/PureFox48) for the upper and lower functions.
- [superwills](https://github.com/superwills) for the `getopt` source.
- [dmon](https://github.com/septag/dmon) by Sepehr Taghidisian, a portable
  directory monitor used for file-system change detection.
- DeepSeek v4 Flash & Pro, Gemini 3, Sonnet 5 and Opus 4.
- Coffee and mate cocido.

First versions were helped by:

- [Mongoose](https://mongoose.ws/) web server library.
- [Matthew Brandly](https://github.com/brandly/wren-json), for his JSON parsing
  and utility functions in Wren.
- [Codeium](https://github.com/codeium) for the [Codeium](https://codeium.com)
  plugin.
- ChatGPT 3 & 3.5.
- Even more coffee and mate cocido.

Explore these projects and recognize the work of their creators.
