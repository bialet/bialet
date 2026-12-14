# Cron Tasks

Bialet allows you to run scheduled code by defining a cron job in a Wren file.

This is useful for running periodic operations like cleaning old records,
sending emails, or syncing external data.

The cron file can be in the root and be called `_cron.wren` or be inside the
`_app` folder, `_app/cron.wren`.

## Basic Usage

To schedule a task, use the `Cron.every` or `Cron.at` helpers methods inside the
Wren cron file. These methods receive a block that is called at the specified
time.

```wren
import "/_app/domain" for Task

// Every 2 minutes
Cron.every(2) { |date| System.log("Hello, from Cron!") }

// At 2:00 AM
Cron.at(2, 0) { |date| Task.clearAll() }
```

The `|date|` argument is the current [Date object](datetime) used for
evaluation. You can ignore it if not needed.

### Helper methods

#### `Cron.every(minutes)`

Runs the job when the current minute is divisible by `minutes`.

```wren
Cron.every(10) { |d| System.log("Runs every 10 minutes") }
```

> **Important:** `Cron.every(n)` uses divisibility, not elapsed time.
> `Cron.every(7)` fires at minutes 0, 7, 14, 21, 28, 35, 42, 49, 56,
> then skips 4 minutes to 0 again. A value above 59 cannot divide the minute,
> so `Cron.every(90)` fires only at minute 0, once an hour, rather than every
> 90 minutes. Use these safe values: 1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30.

#### `Cron.at(hour, minute, dayOfWeek)`

Runs the job when the current time matches the given `hour` and `minute`.

```wren
Cron.at(3, 15) { |d| System.log("Runs at 03:15 every day") }
```

Runs the job when the current time matches the given hour, minute, and day of
week. Days of week: 0 (Sunday) to 6 (Saturday)

```wren
Cron.at(4, 30, 1) { |d| System.log("Runs at 04:30 every Monday") }
```

## Where a tick runs

On POSIX, every tick runs in its **own process**. The supervisor that forks the
HTTP process forks a child, the child re-opens the database (SQLite cannot
share a connection across `fork()`), evaluates the whole cron file once and
exits. That isolation is the point:

- A tick in flight never delays the HTTP process. If the server dies while a
  tick is waiting on an unresponsive host, the replacement starts at once, and
  file-watch migrations keep running.
- A tick that crashes or loops no longer takes the server, the migrations or a
  restart down with it. A tick that never returns stops the ticks: the next one
  waits for it until the server restarts.
- Its writes go to the same database through WAL, exactly like a request's. A
  normal shutdown (SIGINT/SIGTERM) terminates a tick in flight, so it cannot
  write after "Server stopped", and a transaction it had open is rolled back.

The whole cron file is evaluated once on every start, so `Cron.every(1)` always
has a first tick during boot.

Ticks are aligned to the wall clock: each one starts at a minute boundary. A
tick that overruns skips its minute instead of shifting every later one, so
`Cron.at(4, 30)` keeps matching 04:30 rather than drifting off it.

A fork that waits more than 100 ms for the database lock still logs
`Warning fork delayed ...`. Now only a file-watch migration can cause it: it
holds the lock while its Wren code runs.

> **Pitfall:** a cron job that does network I/O has a duration you do not
> control. `Http` calls default to `timeout: 20000` and
> `connectTimeout: 2000` (see [HTTP Calls](http-calls.md)), so a tick that
> contacts N unresponsive hosts takes up to N × 20 s. No request waits for it,
> but the next tick of that job does: a tick still running when the next minute
> arrives means that minute is skipped.

Keep cron jobs short. Do one bounded unit of work per tick, set a small
`timeout`/`connectTimeout` on every outbound `Http` call, and leave the long
or unbounded work (backfills, large mail queues) to a route or an external
worker.

```wren
// Every minute: verify at most a handful of hosts, and never hang on one.
Cron.every(1) { |d|
  for (domain in Domain.pending(5)) {
    Http.get("https://%(domain.name)/.well-known/ai", {
      "timeout": 3000,
      "connectTimeout": 1000
    })
    domain.markChecked()
  }
}
```

On Windows there is no `fork()`: cron ticks and requests share one process, so
a slow tick does not delay startup but does block request handling for its
duration.

## Custom Rules

Each job receives a `Date` object of the current time, which can be used for
custom rules.

```wren
Cron.every(1) { |d|
  if (d.day == 1 && d.hour == 0) {
    System.log("It's the first of the month!")
  }
}
```
