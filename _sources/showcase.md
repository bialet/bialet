# Built with Bialet

Bialet is small on purpose, so the useful question is not "how does it scale to
a million users" but "does a real app survive on it". This page answers that
with one app and its actual numbers.

## dev.ar

[dev.ar](https://home.dev.ar/) is a free `.dev.ar` subdomain service. You
search for a name, sign in, and point the subdomain at whatever you want to run:
a redirect, a server, a project. It is server-rendered HTML with a session
login and a dashboard, built and maintained by one developer, and it has been
running on Bialet since 2023.

It is not a showcase app written for this page. It is the site that pays for the
framework's existence.

### Traffic, 4 to 25 December 2026

> ℹ️ This is a small production app, not a benchmark. For latency, throughput,
> and memory, see [Performance](performance.md).

| Metric                         | Value                              |
| ------------------------------ | ---------------------------------- |
| Requests                       | 710,891 (about 32,300 per day)     |
| Unique IPs                     | 21,981                             |
| Bytes served                   | 817 MB                             |
| 5xx responses                  | 2 (under 0.001%)                   |
| 200 / 302 / 403 / 404          | 6.7% / 3.8% / 1.4% / 8.5%          |
| 444 / 429 / 301 / 410          | 40.4% / 21.0% / 9.7% / 7.2%        |
| Logins (`/iniciar-sesion`)     | 1,308                              |
| Dashboard views (`/dashboard`) | 2,826                              |

Top paths over the same window:

| Path                    | Requests |
| ----------------------- | -------- |
| `/`                     | 77,107   |
| `/robots.txt`           | 9,973    |
| `/.env`                 | 8,555    |
| `/.git/config`          | 7,632    |
| `/index.php`            | 5,691    |
| `/wp-content/debug.log` | 4,298    |
| `/.env.local`           | 4,154    |
| `/.env.production`      | 3,716    |

### What the numbers say

- **Most of the traffic is not users.** nginx answered 287,183 scanner probes
  with 444 and rate-limited 149,127 more with 429. Another 131,053 requests
  ended in 4xx, so four out of five requests are noise.
- **The 5xx rate is the number that matters.** Two responses were 5xx in 22
  days (under 0.001%). Bialet logged 192,636 requests at 10 ms average and
  11 ms p95. A single worker did not fall over.
- **Real usage is small.** 1,308 logins and 2,826 dashboard views in 22 days is
  roughly 60 logins and 130 dashboard views per day. That is exactly the size
  of app Bialet is for.

### What runs it

nginx terminates TLS, applies rate limits, and blocks scanner probes. It proxies
real requests to Bialet; the app is server-rendered pages and a SQLite file.
There is no frontend build, no API gateway, and no JavaScript framework. The one
operational number worth repeating is the 5xx rate: 2 responses out of 710,891
requests.

## Add yours

If you run something on Bialet and want it listed, open a thread in
[GitHub Discussions](https://github.com/bialet/bialet/discussions). Small
internal tools are as interesting as public sites: the point is the shape of
the app, not the visitor count.
