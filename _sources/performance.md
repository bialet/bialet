# Performance

Bialet is a single worker serving one request per connection. That design makes
performance easy to reason about and easy to measure: there is no thread pool,
no connection reuse, and no cache between requests. This page publishes what
the benchmark harness measures, on named hardware, so you can decide whether
one worker is enough for your app.

These are capacity-planning numbers, not a leaderboard. Bialet is not trying to
beat Go or nginx on throughput; it is trying to be fast enough for an internal
tool on a small server, and to say so with measurements instead of adjectives.

## What was measured

[`scripts/perf_bench.py`](https://github.com/bialet/bialet/blob/main/scripts/perf_bench.py)
boots a throwaway app and measures both latency (one request at a time) and
throughput (four clients in parallel, which is more than one worker can serve —
the extra connections queue in the kernel).

| Endpoint  | What the request does                                             |
| --------- | ----------------------------------------------------------------- |
| `static`  | A 3 KB static HTML file, no interpreter                           |
| `hello`   | A `.wren` handler that returns `"ok"` (VM creation and compile)   |
| `markdown`| Render a 60-section Markdown document                              |
| `json`    | Parse and stringify a ~20 KB JSON document                         |
| `rows`    | `SELECT *` over 2,000 rows                                         |
| `render`  | An HTML template interpolating a 500-element list                  |
| `escape`  | HTML-escape a 200-line document                                    |
| `post`    | A form POST with an 8 KB body                                      |
| `upload`  | A 64 KB multipart file upload                                      |

Each request opens a new TCP connection and the server closes it after the
response, exactly as a client sees it in production.

## Test setup

|                  | macOS run                          | Linux run                          |
| ---------------- | ---------------------------------- | ---------------------------------- |
| Machine          | MacBook Air, Apple M3, 16 GB       | Same machine, Ubuntu 24.04 (arm64) |
| OS               | macOS 15.8                         | Docker Desktop 29.9.2 VM           |
| Build            | `make` (`-O2`, clang), arm64       | `make` (`-O2`, gcc), arm64         |
| Requests         | 100 per endpoint, 4 concurrent      | 100 per endpoint, 4 concurrent     |
| Rounds           | 5, best median                     | 3, best median                     |

Both runs used the same source tree. The Linux run is a container on the same
laptop, not a VPS: expect a small machine to be slower and a modern VPS to be
in the same range.

## Results: macOS arm64

| Endpoint   | Median  | p95     | Requests/s (4 clients) |
| ---------- | ------- | ------- | ---------------------- |
| `static`   | 0.27 ms | 0.36 ms | 7,109                  |
| `hello`    | 3.99 ms | 4.58 ms | 266                    |
| `markdown` | 4.15 ms | 4.62 ms | 254                    |
| `json`     | 5.19 ms | 5.97 ms | 199                    |
| `rows`     | 7.56 ms | 8.88 ms | 137                    |
| `render`   | 6.83 ms | 8.39 ms | 150                    |
| `escape`   | 6.22 ms | 7.17 ms | 164                    |
| `post`     | 4.33 ms | 5.03 ms | 237                    |
| `upload`   | 4.06 ms | 4.64 ms | 246                    |

## Results: Linux arm64 (Ubuntu 24.04 container)

| Endpoint   | Median  | p95     | Requests/s (4 clients) |
| ---------- | ------- | ------- | ---------------------- |
| `static`   | 0.14 ms | 0.16 ms | 4,588                  |
| `hello`    | 2.83 ms | 3.13 ms | 350                    |
| `markdown` | 2.91 ms | 3.24 ms | 340                    |
| `json`     | 3.84 ms | 5.44 ms | 286                    |
| `rows`     | 5.40 ms | 6.76 ms | 187                    |
| `render`   | 4.85 ms | 5.00 ms | 209                    |
| `escape`   | 4.71 ms | 5.08 ms | 205                    |
| `post`     | 3.37 ms | 8.30 ms | 294                    |
| `upload`   | 3.03 ms | 3.47 ms | 346                    |

## Startup and memory

Measured on the same builds, five runs each, with an empty app that returns
`"ok"`:

| Metric                        | macOS      | Linux      |
| ----------------------------- | ---------- | ---------- |
| Start to first response       | ~27 ms     | ~26 ms     |
| Peak RSS after first request  | ~6.4 MB    | ~13 MB     |

The Linux build links OpenSSL and libcurl dynamically and its C library keeps
more per-process state, which is most of the difference. Both are small enough
that memory is not the constraint; the single worker is.

## Where a dynamic request spends its time

A `.wren` request runs in a VM that did not exist a millisecond earlier. That
isolation is the design, and it is also where the time goes. Measured on the M3
build above, per request, server CPU only (no socket I/O):

| Phase                                             | Time   |
| ------------------------------------------------- | ------ |
| Replay the core bytecode blob (`wren_core.wren`)  | 0.10 ms |
| Run the core module (classes and primitives)      | 0.08 ms |
| Replay the framework blob (`bialet.wren`)         | 0.11 ms |
| Run the framework module                          | 0.11 ms |
| Bind the native primitives                        | 0.04 ms |
| Compile and run the route file and handler        | 0.05 ms |
| Free the VM (about 2,600 objects)                 | 0.30 ms |
| **Total**                                         | **0.79 ms** |

Two things follow:

- **Nothing in that list is your app.** The handler itself is ~0.05 ms; the
  other 0.74 ms is recreating the framework in a fresh VM and destroying it.
  The bytecode is replayed from a blob (the sources are compiled once per
  process), so the cost is object allocation and teardown, not parsing.
- **Teardown costs as much as boot.** Freeing 2,627 objects takes ~0.3 ms;
  `malloc`/`free` is roughly half of the request's CPU.

The worker therefore pays both costs **between** requests. After a response is
written it frees the spent VM and pre-boots one fresh, request-free VM for the
next request (`bialet_vm_after_response()`); the request that follows starts
with the framework already loaded. The CPU per request is unchanged, and
throughput is unchanged — what changes is what the client waits for. Measured
on both platforms, `hello` endpoint, warm client:

| Platform                            | 5 ms between requests | Back-to-back |
| ----------------------------------- | --------------------- | ------------ |
| Linux (Ubuntu 24.04, 4 vCPU) before | 1.9 ms                | 0.55 ms      |
| Linux (Ubuntu 24.04, 4 vCPU) after  | 0.27 ms               | 0.39 ms      |
| macOS arm64 before                  | 2.51 ms               | 0.77 ms      |
| macOS arm64 after                   | 0.58 ms               | 0.64 ms      |

The gap is wider than the 0.79 ms above because a VM booted right after a
response runs against memory the previous VM just warmed; a boot that happens
after a few idle milliseconds has to fault those pages back in. Linux returns
the freed pages too, so the effect is there and even larger in relative terms;
macOS simply costs more per page.

The rest of the endpoint table moves with the same ~0.17–0.2 ms that leaves the
critical path. `perf_bench.py`, sequential client, Linux 4 vCPU:

| Endpoint   | before  | after   |
| ---------- | ------- | ------- |
| `hello`    | 0.70 ms | 0.53 ms |
| `markdown` | 0.78 ms | 0.63 ms |
| `escape`   | 0.80 ms | 0.64 ms |
| `post`     | 0.74 ms | 0.60 ms |
| `upload`   | 0.74 ms | 0.59 ms |
| `json`     | 1.27 ms | 1.13 ms |
| `rows`     | 2.48 ms | 2.32 ms |
| `render`   | 1.68 ms | 1.65 ms |
| `static`   | 0.11 ms | 0.11 ms |

Throughput under four concurrent clients is unchanged within noise (for example
`hello` 1.83k → 1.87k req/s, `json` 805 → 843 req/s), which is the honest
expectation: the work moved, it did not shrink. RSS is unchanged (~7.8 MB on
macOS).

The remaining 0.45 ms of boot cannot be removed without changing the isolation
model: the framework has to exist in the VM before the handler runs. Reusing a
VM across requests is not possible as-is (`Response.init` runs once per VM, and
the handler's module keeps its globals), and forking a pre-booted VM per request
measured ~0.35 ms of `fork()` on macOS — more than the boot it would save. Both
are roadmap items, not free wins.

## Hashing

These are the costs that show up in login and registration rather than in the
endpoint table above. Measured on the same M3 with the same `make` build. The
`Util.*` rows are a Wren loop calling the function, so they include the per-call
overhead a handler actually pays; `perf_bench.py` does not cover any of this.

| Operation                        | Time     | Throughput        |
| -------------------------------- | -------- | ----------------- |
| `Util.sha256`, short string      | 1.2 µs   | —                 |
| `Util.sha256`, 1 MB              | 0.71 ms  | ~1.5 GB/s         |
| `Util.sha256`, 1 MB without SSL  | 5.1 ms   | ~200 MB/s         |
| `Util.hash` / `Util.verify`      | ~100 ms  | —                 |
| `Util.encrypt`, 64-hex raw key   | ~0.1 ms  | —                 |
| `Util.encrypt`, passphrase       | ~100 ms  | —                 |

Of the 1.2 µs for a short `Util.sha256`, only ~0.3 µs is the digest: the rest is
the Wren call, string allocation and the 64-character hex result. Bulk input is
where the implementation matters, and that is the 7x between the two 1 MB rows.

`Util.hash` and `Util.verify` are PBKDF2-HMAC-SHA256 with 600,000 iterations
([Security](security.md#password-storage)). They are slow on purpose; the number
is the security parameter. Two things follow for capacity planning:

- A login does not cost 4 ms like a CRUD page, it costs ~100 ms of one worker.
  Four workers behind a proxy serve roughly 40 logins/s at saturation, and each
  in-flight login delays every other request on that worker.
- `Util.encrypt` with a passphrase pays the same 600,000 iterations per call, so
  encrypting in a loop is measured in seconds. Pass a 64-hex raw key
  (`openssl rand -hex 32`) instead: it skips the KDF entirely and costs ~0.1 ms
  regardless of payload size.

Hash large payloads with a purpose-built streaming tool outside the request path
if you do it per upload; SHA-256 at 1.5 GB/s still means a 1 GB body holds the
worker for most of a second.

## How to read these numbers

- **A dynamic page costs 3–7 ms, and almost none of it is your SQL.** The
  handler is ~0.05 ms; the rest of the engine time is the framework VM being
  built and torn down (see above). The handler's own bytecode is cached with
  `-x`/`--cache`; the VM boot is pre-booted between requests, so what remains
  is the framework instantiation, not parsing.
- **Throughput is roughly `1000 / median`** once the queue is saturated, and
  it scales with workers. Four workers on a four-core box serve about four
  times the requests per second, sharing one SQLite file.
- **Latency is queueing.** At 4 clients, the fourth request waits for the
  three in front of it. That is why p95 grows when clients are added: the
  server is honest about being sequential.
- **Static files are the fast path.** If a page can be prerendered, let the
  reverse proxy serve or cache it.

Two limits are documented in [Deployment](deployment.md) and show up in
practice: the listen backlog is 10, so a burst larger than that can be refused
before the worker accepts it, and there is no keep-alive, so every request pays
a TCP handshake. A reverse proxy absorbs both.

## Reproduce it

```bash
make
python3 scripts/perf_bench.py --rounds 5 --requests 100 --concurrency 4
```

Add `--json out.json` to keep the raw timings, and `--baseline out.json` to
compare two builds (for example, before and after a change to the request
path). The machine will not match this one; the ratios will.
