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
automatically — no browser extensions, no WebSocket server, no extra process.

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

The Wren VM also reloads automatically on `.wren` file changes — this is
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

SQL still works for the duration of the run — migrations, cron, sessions and
uploads included — so a page can create a throwaway table and read it back
while the server lives. See [Options](usage.md#options) for the details.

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
