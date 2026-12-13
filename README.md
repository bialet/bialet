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
HTTP server and a built-in SQLite database — **in a single binary**, with
no configuration files, no runtime dependencies, and no build step. Routes
follow the filesystem: each `.wren` file is a handler that returns a response
body. It is written in C17 and runs on Linux, macOS, and Windows.

## Install

On Debian and Ubuntu, install it from the PPA:

```bash
sudo add-apt-repository ppa:bialet/bialet
sudo apt update
sudo apt install bialet
```

Prebuilt binaries and an install script are available for macOS ARM,
Ubuntu x86_64, Ubuntu ARM64, and Alpine x86_64.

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
archives](https://bialet.dev/installation.html). On Windows, install with
`winget install Bialet.Bialet` or from the Scoop bucket
`bialet/scoop-bialet`; otherwise download the `.zip` from the [latest
release](https://github.com/bialet/bialet/releases/latest).

## Quickstart

Learn how to build a simple poll app at the
[getting started documentation](https://bialet.dev/getting-started.html).

### Linux or macOS

```bash
cd /path/to/project
bialet dev
```

### Windows

Copy the `bialet.exe` file on your project folder and double click it.

Double-clicking `bialet.exe` in File Explorer starts it in dev mode: live
reload, in-browser error display, and the browser opens automatically. Run it
from a terminal to start without dev mode.

## Tradeoffs

Small has limits. These are the ones that come with Bialet:

- **One worker per process, with instant queueing.** Requests are served
  sequentially per worker. For parallel concurrency on multi-core servers,
  spin up multiple local instances behind Caddy or nginx — see
  [Deployment](https://bialet.dev/deployment.html).
- **HTTP/1.1, one request per connection, no native TLS.** Every response
  carries `Connection: close`; there is no keep-alive. Put nginx, Apache, or
  Caddy in front for HTTPS, HTTP/2, rate limiting, and request buffering. See
  [Deployment](https://bialet.dev/deployment.html).
- **SQLite is the database.** One SQLite file (`_db.sqlite3` by default), no
  external database server. WAL mode is available with `-w`.
- **Wren only, basic tooling.** Apps are written in Wren. The [VS Code and Vim
  plugins](https://bialet.dev/editor-support.html) provide syntax highlighting;
  autocomplete and an LSP are on the roadmap.
- **No package registry.** External modules are imported from GitHub paths;
  there is no package format, manifest, or build step. See [External
  Modules](https://bialet.dev/external-modules.html).
- **No WebSockets.** Request/response HTTP only. Use polling or an external
  service for realtime features.

## Status

Bialet has been in development since 2023 and runs in production at
[home.dev.ar](https://home.dev.ar/). It is maintained by one developer, with
no commercial support or SLA. Bugs go to
[GitHub Issues](https://github.com/bialet/bialet/issues); questions go to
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

Requires a C17 compiler, `make`, `git`, and development headers for SQLite,
libcurl, and OpenSSL. See [CONTRIBUTING.md](CONTRIBUTING.md#prerequisites) for
other distributions, cross-compiling (including Windows), the full list of
`make` targets, and the development workflow.

### Optional: mimalloc

`make MIMALLOC=1` links [mimalloc](https://github.com/microsoft/mimalloc)
instead of the C library allocator. Bialet allocates heavily on every request
(compiled strings, query rows, rendered page buffers), and the allocator alone
showed up as roughly a third of the sampled CPU time on a small VPS, so this is
one of the few dependencies that pays for its weight:

| `mixed` workload, 1 site, 5×10 s, 4 connections | median rps | p50 | p90 |
| --- | ---: | ---: | ---: |
| default (glibc malloc) | 123.5 | 29.6 ms | 105.9 ms |
| `MIMALLOC=1` | 164.1 | 21.7 ms | 106.2 ms |

Numbers are from the project's 2-core reference box, with the load client on
the same host; treat them as a ratio, not a promise. The official Linux
release binaries and the Debian/Ubuntu package already enable it; macOS and
Windows releases do not. For a source build it needs the mimalloc library
(`libmimalloc-dev` on Debian/Ubuntu, `mimalloc-devel` on Fedora) and is
opt-in: a plain `make` pulls in no extra dependency and no allocator is
vendored. `pkg-config libmimalloc` is used when it exists, with `-lmimalloc`
as the fallback. `make MIMALLOC=1` relinks an existing build; leave the
variable out to go back to the default allocator. `make static MIMALLOC=1`
links the static archive, which is how the release builds do it.

mimalloc 3.x reserves roughly a gigabyte of address space up front, which does
not fit the default 128 MB `-m` budget an HTTP child is confined to, so use the
2.x line (the releases link 2.5.3).

## Development

Run the freshly built binary against an app directory (the last positional
argument is the app root, defaulting to the current directory):

```bash
./build/bialet /path/to/dev-app
```

### Command-line options

```
Usage: bialet [options] [dev] [root_dir]
```

Every option has a short and a long form; values accept `--option value` or
`--option=value`.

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

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup and guidelines.

## Roadmap

See [ROADMAP.md](ROADMAP.md) for planned features and improvements.

## License

Bialet is released under the MIT license, allowing users to freely use, modify,
and distribute the software with fewer restrictions.

## Credits

~I copy a lot of code from all over the web~ Bialet incorporates the work of
several open-source projects and contributors. We extend our gratitude to:

- The [Wren programming language](https://wren.io), for its lightweight,
  flexible, and high-performance capabilities.
- [PureFox48](https://github.com/PureFox48) for the upper and lower functions.
- [superwills](https://github.com/superwills) for providing the `getopt` source.
- [dmon](https://github.com/septag/dmon) by Sepehr Taghidisian – a portable
  directory monitoring library used for file-system change detection.
- DeepSeek v4 Flash & Pro, Gemini 3, Sonnet 5 and Opus 4.
- Coffee and mate cocido.

First versions were helped by:

- [Mongoose](https://mongoose.ws/) web server library.
- [Matthew Brandly](https://github.com/brandly/wren-json), for his invaluable
  contributions to JSON parsing and utility functions in Wren.
- [Codeium](https://github.com/codeium) for the [Codeium](https://codeium.com)
  plugin
- ChatGPT 3 & 3.5
- Even more coffee and mate cocido.

We encourage users to explore these projects and recognize the efforts of their
creators.
