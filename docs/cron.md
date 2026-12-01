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
> then skips 4 minutes to 0 again. `Cron.every(90)` **never** fires because
> 90 does not divide 60. Use these safe values: 1, 2, 3, 4, 5, 6, 10, 12,
> 15, 20, 30.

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

On POSIX, the cron file runs in the **supervisor**, the parent process that
forks the HTTP process and restarts it if it dies. The whole cron file is
evaluated once on every start, so `Cron.every(1)` always has a first tick
during boot.

A tick and a start or restart share one lock: the supervisor holds it for the
length of a tick and takes it again before `fork()`. A tick that is still
running therefore delays the server (or the replacement of a crashed HTTP
process) by its own duration. The process stays up and the port keeps
listening, so the kernel accepts connections and they are answered only when
the tick finishes — it looks like a slow boot, not like a crash. When the wait
exceeds 100 ms the supervisor logs it:

```
Warning fork delayed 6240ms by a background run (a cron tick or a file-watch
migration holds the lock while its Wren code runs; ...)
```

> **Pitfall:** a cron job that does network I/O has a duration you do not
> control. `Http` calls default to `timeout: 20000` and
> `connectTimeout: 2000` (see [HTTP Calls](http-calls.md)), so a tick that
> contacts N unresponsive hosts can keep a fresh server from answering for
> N × 20 s.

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
