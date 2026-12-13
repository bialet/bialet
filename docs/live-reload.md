# Live Reload

```bash
bialet dev
```

`bialet dev` starts a server from the current directory with live reload
already on. It also enables the in-browser error display and opens your browser
(see [Getting Started](../getting-started/2-setup)). Both are on for that run
only: nothing is written to the database, so a later plain `bialet` start does
not inherit them.

When enabled, Bialet injects a small polling script into every HTML response.
The script checks for file changes once per second and reloads the page
automatically: no browser extensions, no WebSocket server, no extra process.

## Enabling

Live reload is controlled by the `BIALET_LIVE_RELOAD` configuration key.

Set it once in your development database:

```bash
bialet -r 'Config.enable("BIALET_LIVE_RELOAD")' .
```

Or directly:

```bash
bialet -r 'Config.set("BIALET_LIVE_RELOAD", "1")' .
```

Disable it:

```bash
bialet -r 'Config.disable("BIALET_LIVE_RELOAD")' .
```

A flag set with `Config.enable` lives in the SQLite database, so it travels
with any copy of `_db.sqlite3`. Do not ship a development database with
`BIALET_LIVE_RELOAD` or `BIALET_SHOW_ERRORS` enabled.

> ⚠️ Pitfall: `BIALET_LIVE_RELOAD` is read when the server starts. Enabling or
> disabling it while a server is running requires a restart.

To check if it's currently active:

```wren
if (Config.bool("BIALET_LIVE_RELOAD")) {
  System.print("Live reload is on")
}
```

## How It Works

### Script injection

When live reload is enabled, Bialet appends a `<script>` tag to every HTML
response, right before `</body>` (or at the end if no `</body>` is present).
The script polls the `/_livereload` endpoint every second.

### The `/_livereload` endpoint

This is an internal route handled by the server before any Wren code runs.
It returns a plain-text version number that updates whenever a file in the
app directory changes.

```
GET /_livereload → 200 OK
Content-Type: text/plain

1746554321
```

When the browser sees a different version number from its last poll, it calls
`location.reload()`.

### File watching

Bialet uses inotify (on Linux) to watch the app directory for changes. When
any file is created, modified, or deleted, the version number updates and the
next poll picks it up.

The Wren VM also reloads automatically on `.wren` file changes: this is
independent of live reload and happens regardless of the config setting.

Start the server with `--no-watch` to turn the watcher off entirely:

```bash
bialet dev --no-watch
```

With it, no file event fires: the `/_livereload` version never changes, so the
browser never reloads, and migrations and cron installs are not re-run when
their file is saved. Pages are still recompiled on the next request (unless
`-x` caches them), so a page edit shows up when you reload by hand. Migrations
and cron still run once at startup; editing `_migration.wren` or `_cron.wren`
then requires a restart to take effect. See
[Editing migrations without applying them](usage.md#editing-migrations-without-applying-them).

### Sites with no database

A static site or a prototype with no data of its own should not leave a
`_db.sqlite3` in the project. `--no-db` points the database at a throwaway file
in the system temp directory and removes it on exit, so nothing appears in the
app tree and every restart starts clean:

```bash
bialet dev --no-db /path/to/site
```

SQL still works for the duration of the run (migrations, cron, sessions and
uploads included), so a page can create a throwaway table and read it back
while the server lives. See [Options](usage.md#options) for the details.

## Regenerating a file on change

Most apps need nothing here: a hand-written `style.css` and a small `app.js` are
static files, and Bialet serves them. When an asset is *generated* from sources
(a concatenated stylesheet, a script bundle, a Sass build), `-R`/`--watch-run`
runs the generator for you, so `bialet dev` is still the only command:

```bash
bialet dev -R _scripts/minificar-css -S 'css/site.min.css' .
```

`--watch-run` runs the command once at startup and again whenever a file in the
app directory changes. The startup run happens before the browser opens, so a
generated file is in place for the first request instead of 404ing until the
next save. It is a watcher option, not a `dev` one: a plain `bialet` start runs
it too, and with `--no-watch` only the startup run happens.

`--watch-skip` names the paths whose changes are not changes: they do not run
the command and do not bump `/_livereload`. Without it, a command that writes
its output inside the app tree would reload the page, the page would ask for
that output, and the command would write it again: a reload loop once per
second. Several paths go in one comma-separated list
(`-S 'css/site.min.css,js/app.min.js'`), and `*` crosses `/`, so `-S '*.min.css'`
covers every directory.

The command runs with the directory Bialet was started from as its working
directory, not necessarily the app root (`bialet dev /path/to/app` from
elsewhere keeps your shell's directory), so give the script a path that works
from there or an absolute one. Its output goes to the terminal (and to `-l`).
A non-zero exit is reported as `Watch command failed ...` and the server keeps
serving the previous files: a broken generator must not take the server down.

One save reaches the watcher as a burst of events, so the command is coalesced
to at most one run per 250 ms. The window is leading-edge: it starts when a run
starts, so a second save that lands inside it is picked up by the next change
rather than rebuilt twice. Make the generator cheap and idempotent anyway:
write the output only when its content changed (`cmp` plus `mv`), so a save
burst does not rewrite the file at all.

> ⚠️ Pitfall: `--watch-run` runs a shell command whenever a file changes. It is
> a dev-machine option: do not put it in a systemd unit, a container start
> command, or anything else that serves real users. Use `--no-watch` there.

See [Templates](template.md) for the generated-stylesheet recipe.

## Limitations

- **Polling, not push.** There's a 1-second delay between saving a file and
  the browser reloading. For CSS-only changes, consider a tool that injects
  stylesheets directly.
- **No WebSocket.** Bialet speaks HTTP/1.1 with `Connection: close` and runs
  in a single process. Polling is the simplest approach that works everywhere
  without adding dependencies.
- **Full page reload only.** The script calls `location.reload()`. State
  in JavaScript variables or form inputs is lost.

> ⚠️ Pitfall: Enabling live reload on a production database injects the
> script into every page served to real users. The `/_livereload` endpoint
> becomes publicly accessible. Only enable it in development.
