# Deployment

Bialet is a single binary: copy it to your server alongside your `.wren`
files and you're deployed. This guide covers setting up a production-ready
environment with a reverse proxy, systemd, and Docker.

For the whole setup assembled in one place (immutable release directories, an
external database, and versioned upgrades) see
[Hosted Deployment](hosted-deployment.md). This page stays the reference for
each piece.

## Why a Reverse Proxy?

Bialet speaks **HTTP/1.1** and does not support HTTPS natively. Every
response carries `Connection: close`: one request per connection, no
keep-alive, no pipelining, no chunked bodies. Running it behind a reverse
proxy (nginx, Apache, or Caddy) gives you:

- **TLS termination**: HTTPS for your users
- **HTTP/1.1 or HTTP/2** between the client and the proxy
- **Static file caching and gzip**: the proxy compresses and caches assets;
  Bialet does neither (see [Static Files](#static-files))
- **Security**: Bialet only needs to listen on `127.0.0.1`, not the public
  internet

You *can* expose Bialet directly with `-h 0.0.0.0`, but this is not
recommended for production.

Bialet is **single-threaded per worker**: each process accepts and serves one
connection at a time, in a blocking loop. A request that arrives while the
worker is busy waits in the kernel's listen queue, so its latency is the
duration of the request in front of it. That is milliseconds for typical CRUD
pages, and the built-in header/body deadlines stop a stalled client from
holding the worker forever. For more concurrency, run several workers behind
the proxy (see [Scaling](#scaling-multiple-workers-on-one-host)).

The worker's listen backlog is 10, so a burst larger than that can be refused
before the worker ever accepts it. The proxy holds the burst in its own event
loop and feeds the worker only as it frees up: one more reason not to expose
Bialet directly.

Measured latency and throughput for one worker are in
[Performance](performance.md); they are what makes the trade-off concrete.

The proxy is therefore not just for TLS: it is the layer that absorbs slow
clients, connection churn, and request buffering, and, when you scale, the
load balancer. Treat the proxy as part of your security posture, not a
convenience (see [Security](security.md) and the hardening section below).

## Scaling: Multiple Workers on One Host

One worker serves one request at a time, but that is a queueing limit, not a
hard ceiling. If 30 ms of requests are queued in front of yours, you wait
30 ms. For a typical CRUD page that is invisible; for a page that runs a slow
report query, every request behind it waits for the duration of that query.

When that matters, run several Bialet processes against the same app directory,
each on its own port, and let the proxy load-balance between them:

```bash
bialet -p 7001 -w /www/example.com
bialet -p 7002 -w /www/example.com
bialet -p 7003 -w /www/example.com
```

nginx:

```nginx
upstream bialet {
    server 127.0.0.1:7001;
    server 127.0.0.1:7002;
    server 127.0.0.1:7003;
}

# inside the server block from "Reverse Proxy Setups" below
location / {
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    # Overwrite, never append: Bialet reads the first entry as the client IP.
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header Forwarded "";
    proxy_pass http://bialet;
}
```

Caddy:

```
example.com {
    reverse_proxy 127.0.0.1:7001 127.0.0.1:7002 127.0.0.1:7003 {
        # Caddy *appends* to X-Forwarded-For by default and Bialet reads the
        # first entry, so overwrite it with the address Caddy saw. Without this
        # line the client chooses the address the login throttle keys on.
        header_up X-Forwarded-For {remote_host}
        header_up -Forwarded
    }
}
```

This is worker scaling on one machine, not a cluster. The workers share one
SQLite file, so the constraints of a single database still apply:

- **One writer at a time.** SQLite serializes writes. A worker waits up to
  5 seconds for the lock (`sqlite3_busy_timeout`) and then returns an error.
  Enable WAL mode (`-w`) so readers do not block on a writer, and keep the app
  and database on a local disk, not NFS or another network filesystem.
- **Sessions are shared.** They live in the `BIALET_SESSION` table, so any
  worker can serve any request. Sticky sessions are not required.
- **Migrations run in every process at startup.** Keep `_migration.wren`
  idempotent (`CREATE TABLE IF NOT EXISTS`, ...), and start the workers one at
  a time on the first deploy so two of them do not run the same migration
  concurrently.
- **Resource limits are per worker.** `-m` and `-c` apply to each process, so
  three workers get three times the memory and CPU budget. Size them against
  the host, not the app.
- **Each worker needs its own port.** `-p` is per process; the supervisor and
  HTTP child for one worker are independent of the others.

> **Pitfall: cron runs once per worker.**
> `_cron.wren` is evaluated once a minute by every process, so four workers
> fire every job four times. Make jobs idempotent, or gate them with a
> database flag so only one worker does the work. There is no `--no-cron`
> flag yet.

Scaling across machines is a different problem: it needs a shared database
server, which Bialet does not support. That is the point at which a different
stack fits better.

## No Restart Needed on Deploy

When you push new code to your server, the Bialet server **does not need to
be restarted**. It watches `.wren` files for changes and picks them up
automatically.

### Auto-Migration

If your app has a `_migration.wren` file (or `/_app/migration.wren`), any
pending database migrations run automatically **each time the migration file
is created or modified**. Just deploy the new file and Bialet runs the
migrations before serving the next request. No manual steps, no downtime.

This means your deploy flow is:

```bash
scp -r ./src/* user@your-server:/www/your-app/
# Done. Migrations run, code reloads, server keeps running.
```

## Health Checks

Every server answers `/_health` on loopback:

```bash
curl -fsS http://127.0.0.1:7001/_health
```

```json
{"status":"ok","version":"{{bialet_version}}","uptime_seconds":42,"database":"ok"}
```

It returns `200` when a `SELECT 1` succeeds, or `503` with
`"database":"error"` when the database is unusable. `uptime_seconds` counts
from process start. `GET` and `HEAD` are supported; other methods get `405`.

The endpoint is deliberately **direct-loopback only**: it checks the socket peer
and the `Host` header, and returns the normal `403` to anyone else. The `Host`
must be `127.0.0.1`, another `127.0.0.0/8` literal, or `localhost`, optionally
with a port. A request carrying `X-Real-IP`, `Forwarded`, `Via`, or any
`X-Forwarded-*` header is treated as proxied and refused too, so a remote client
cannot reach it by forging a header and a same-host proxy cannot publish it by
forwarding every path. The `Host` check also blocks a DNS-rebinding page from
reading the endpoint through a browser on the same machine. That makes it usable
by a local supervisor or a Docker `HEALTHCHECK`, and invisible on a public
listener.

Docker:

```dockerfile
HEALTHCHECK --interval=30s --timeout=3s --retries=3 \
  CMD curl -fsS http://127.0.0.1:7001/_health || exit 1
```

systemd:

```ini
ExecStartPost=/usr/bin/curl -fsS --retry 5 --retry-connrefused http://127.0.0.1:7001/_health
```

If the proxy needs to expose a public health URL, give it its own route in the
app. Do not proxy `/_health` to the internet: the loopback rule is the only
access control it has.

## Static Files

Bialet serves static files (CSS, JS, images, fonts) directly. The
`Content-Type` comes from the extension, case-insensitively, following MDN's
common MIME types: fonts as `font/woff2`, `font/woff`, `font/ttf`, `font/otf`,
JavaScript as `text/javascript`, icons as `image/vnd.microsoft.icon`, plus
images, audio and video, `application/wasm`, web manifests, source maps, CSV and
Markdown. Text types name UTF-8 explicitly. Anything else is sent as
`application/octet-stream`. Every static response also carries
`X-Content-Type-Options: nosniff`. `/favicon.ico` is served from the app root
when you ship one there; otherwise Bialet answers with its embedded icon.

That is all Bialet does for a static file: no `Cache-Control`, `ETag`,
`Last-Modified` or `Content-Encoding`, and no conditional-request path: an
`If-None-Match` or `If-Modified-Since` request gets the full file back with
`200`. Bialet never compresses a body either. Caching, revalidation and
compression belong to the reverse proxy. Pick one of the two cache strategies
below and turn compression on.

Wren responses start with `Cache-Control: no-store`
([Security](security.md#other-defaults)), which keeps them out of a shared
cache. An explicit static file is public by design; anything served through
Wren is a dynamic response until the app says otherwise.

### Serve public assets from the proxy (recommended)

A dedicated directory that holds only public assets (no `.wren` files, no
`_db.sqlite3`, nothing private), answered by nginx instead of proxied:

```nginx
location /assets/ {
    alias /srv/example/public/;
    add_header Cache-Control "public, max-age=2592000, immutable";
    add_header X-Content-Type-Options nosniff;
    access_log off;
}
```

A location-level `add_header` replaces the server-level ones nginx would
otherwise inherit, so this block sets `nosniff` itself: copy any other security
header you rely on into it. `expires` plus an explicit `Cache-Control` would
emit two headers for one policy; use one.

nginx opens the file itself, so it generates the `ETag` and `Last-Modified` and
answers `If-None-Match`/`If-Modified-Since` with `304` on its own. Bialet never
sees the request. Because the browser will not revalidate for a month, the URL
must change when the file changes: add a version or a content hash
(`/assets/app.css?v=42`, `app.9f3c1a.css`) and update the reference on every
deploy. A fixed URL plus `max-age` is a trap: the old file stays in every
browser that saw it, with no way to revoke it. A missing asset is now nginx's
`404`, not Bialet's page: the directory has to be complete.

> ⚠️ Pitfall: do not point `alias`/`root` at the app directory. It holds your
> `.wren` route files, `_db.sqlite3` and other private files; Bialet runs the
> first and refuses the rest, but a proxy serving from it answers
> `GET /index.wren` with your source code and `GET /_db.sqlite3` with your
> database. Serve a directory that holds nothing but public assets.

### Cache Bialet responses with `proxy_cache` (alternative)

If the assets cannot move (they live in the app directory, or Wren generates
them), put nginx's cache in front. The only safe shape caches on the response
headers Bialet sends and nothing else:

```nginx
# http context
proxy_cache_path /var/cache/nginx/bialet levels=1:2 keys_zone=bialet:10m
                 inactive=1h max_size=1g;

server {
    # ...
    location / {
        # ... the proxy_set_header lines and proxy_pass from below ...
        proxy_cache bialet;
        proxy_cache_key "$scheme$host$request_uri";
        proxy_cache_valid 200 1h;
        add_header X-Cache-Status $upstream_cache_status;
    }
}
```

- **Do not set `proxy_ignore_headers Cache-Control` or
  `proxy_ignore_headers Set-Cookie`.** With them, nginx caches Wren 200s and
  any 200 that carries `Set-Cookie`. Without them, Bialet's `no-store` keeps
  every dynamic response out, and only static files (which send no
  `Cache-Control` at all) are stored, plus any Wren response the app marked
  cacheable itself.
- **Never derive the decision from the URL suffix or `Content-Type`.** See the
  pitfall below: `/notes/42.css` can be a page served by Wren.
- **There is no revalidation upstream.** Bialet sends no `ETag` or
  `Last-Modified`, so when `proxy_cache_valid` expires nginx refetches the
  whole file. Keep the TTL short (`1h`) and version asset URLs, as above.
- **A deploy can serve stale files** until the cached entry expires. Purge the
  cache as part of the release: `proxy_cache_purge` on a commercial build, or
  emptying the directory.

This caches at the proxy, not in the browser: unless the app sets its own
`Cache-Control`, clients still fetch from nginx on every page view.
`X-Cache-Status` reports `MISS`/`HIT`/`BYPASS` and makes the behaviour visible.

> ⚠️ Pitfall: do not label responses cacheable by URL suffix or by
> `Content-Type` at the proxy. Bialet routes `/notes/42.css` to `notes.wren`
> when no such file exists, and serves uploaded images through Wren, so a rule
> like "`*.css` is public for a week" can store one user's page and replay it
> to another. Wren responses say `Cache-Control: no-store` by default; set a
> longer `Cache-Control` in the app (`Response.header(...)`) only on responses
> you know are public.

### Compression

nginx:

```nginx
gzip on;
gzip_vary on;
gzip_min_length 1024;
gzip_comp_level 5;
gzip_types text/css text/plain text/xml application/json
           text/javascript application/javascript application/wasm
           image/svg+xml;
```

`gzip on` already covers `text/html`; listing it again does nothing. Do not add
fonts (`woff2`, `woff`), images (`png`, `jpg`, `webp`, `avif`) or video: they
are compressed already, so gzipping them costs CPU and saves nothing.
`gzip_vary on` sends `Vary: Accept-Encoding`, so a shared cache never replays a
compressed body to a client that cannot decode it.

> ⚠️ Pitfall: do not compress a page that renders a secret (a session or CSRF
> token) next to input the attacker can control, such as a reflected query
> parameter. Comparing compressed sizes across guesses leaks the secret
> (BREACH). Keep those routes identity-encoded, or turn compression off for
> them; caching headers do not help.

Brotli is a separate module, packaged by most distributions:

```nginx
brotli on;
brotli_min_length 1024;
brotli_types text/css text/plain text/xml application/json
             text/javascript application/javascript application/wasm
             image/svg+xml;
```

Keep the same type list as `gzip_types`. The Apache blocks below pass the same
MIME list to `AddOutputFilterByType DEFLATE`; Caddy's `encode gzip zstd`
compresses text types by default and needs no list.

## Reverse Proxy Setups

### nginx

A complete, production-shaped pair of server blocks. The comments explain the
choices that are specific to Bialet; the rest is ordinary TLS termination.

```nginx
# http context: rate limits for the routes that cost the worker real CPU.
# One worker serves one request at a time, and each login attempt spends
# ~100 ms in PBKDF2 (see Security § Login Throttling).
limit_req_zone  $binary_remote_addr zone=bialet_login:10m rate=10r/m;
limit_conn_zone $binary_remote_addr zone=bialet_conn:10m;

upstream bialet_app {
    server 127.0.0.1:7001;
    # No `keepalive`: Bialet answers every response with `Connection: close`,
    # so there is no connection for nginx to reuse. A keepalive pool here is
    # dead weight, not a speedup.
}

server {
    listen 80;
    listen [::]:80;
    server_name example.com;

    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    # nginx >= 1.25.1. On older versions use `listen 443 ssl http2;`.
    http2 on;
    server_name example.com;

    ssl_certificate     /etc/letsencrypt/live/example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/example.com/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache   shared:bialet_ssl:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    server_tokens off;
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    # Keep this at or below Bialet's own -b cap (default 128 KB is too small
    # for uploads; raise both together). See "Hardening the Proxy".
    client_max_body_size 1m;
    client_header_timeout 10s;
    client_body_timeout 10s;
    limit_conn bialet_conn 30;

    # Only the expensive route is throttled; everything else is cheap.
    location = /login {
        limit_req zone=bialet_login burst=3 nodelay;
        limit_req_status 429;
        proxy_pass http://bialet_app;
        include /etc/nginx/bialet-proxy.conf;
    }

    # Every request goes to Bialet, static files included: it runs .wren files
    # and refuses private ones. No `root` pointing at the app directory.
    location / {
        proxy_pass http://bialet_app;
        include /etc/nginx/bialet-proxy.conf;
    }
}
```

with the shared proxy settings in `/etc/nginx/bialet-proxy.conf` (or copied
into both locations):

```nginx
proxy_http_version 1.1;
proxy_set_header Host              $host;
proxy_set_header X-Real-IP         $remote_addr;
# Overwrite, never append: Bialet reads the first entry as the client IP (it is
# what per-IP login throttling keys on), and `$proxy_add_x_forwarded_for` would
# let a client inject its own address in front of the real one.
proxy_set_header X-Forwarded-For   $remote_addr;
# Bialet decides the cookie Secure flag from these two headers.
# Set the first, drop whatever the client sent in the second.
proxy_set_header X-Forwarded-Proto $scheme;
proxy_set_header Forwarded         "";

proxy_connect_timeout 5s;
proxy_send_timeout    60s;
proxy_read_timeout    60s;

# Buffer at the proxy. The worker writes its response and immediately moves on
# to the next client; buffering means a slow client cannot hold it.
proxy_buffering         on;
proxy_request_buffering on;
```

`proxy_read_timeout` must exceed the slowest handler you accept: it is the time
from sending the request upstream to receiving the first response byte.

For Let's Encrypt TLS, the two blocks above are already the complete setup
(`certbot --nginx` produces something close); the only Bialet-specific part is
the `location` blocks.

### Apache

Enable the modules:

```bash
sudo a2enmod proxy proxy_http rewrite headers deflate reqtimeout ssl http2
```

```apache
<VirtualHost *:443>
    ServerName example.com
    Protocols h2 http/1.1

    SSLEngine on
    SSLCertificateFile      /etc/letsencrypt/live/example.com/fullchain.pem
    SSLCertificateKeyFile   /etc/letsencrypt/live/example.com/privkey.pem
    SSLProtocol             -all +TLSv1.2 +TLSv1.3
    SSLHonorCipherOrder     off
    SSLSessionTickets       off

    Header always set Strict-Transport-Security "max-age=31536000"
    Header always set X-Content-Type-Options "nosniff"
    Header always set Referrer-Policy "strict-origin-when-cross-origin"

    # Keep this at or below Bialet's own -b cap. See "Hardening the Proxy".
    LimitRequestBody 1048576
    RequestReadTimeout header=10-20,MinRate=500 body=20,MinRate=500

    # Gzip text types. Fonts, images and video are compressed already.
    <IfModule mod_deflate.c>
        AddOutputFilterByType DEFLATE text/html text/css text/plain text/xml
        AddOutputFilterByType DEFLATE application/json
        AddOutputFilterByType DEFLATE text/javascript application/javascript
        AddOutputFilterByType DEFLATE application/wasm image/svg+xml
    </IfModule>

    # Proxy, never forward: this vhost is not an open proxy.
    ProxyRequests Off
    ProxyPreserveHost On
    ProxyTimeout 60
    # Bialet answers with `Connection: close`, so a backend connection pool has
    # nothing to reuse. Say so explicitly instead of leaving it to chance.
    SetEnv proxy-nokeepalive 1

    # Every request goes to Bialet, static files included: it runs .wren files
    # and refuses private ones. No DocumentRoot pointing at the app directory.
    ProxyPass        / http://127.0.0.1:7001/ connectiontimeout=5 retry=0
    ProxyPassReverse / http://127.0.0.1:7001/

    # Overwrite, never append: Bialet reads the first entry as the client IP,
    # which is what per-IP login throttling keys on.
    RequestHeader set X-Real-IP       "%{REMOTE_ADDR}s"
    RequestHeader set X-Forwarded-For "%{REMOTE_ADDR}s"
    RequestHeader set X-Forwarded-Proto "https"
    RequestHeader unset Forwarded
</VirtualHost>
```

Notes that differ from the nginx section:

- **`%{REMOTE_ADDR}` is the real client only when Apache is the edge.** If a CDN
  sits in front, enable `mod_remoteip` (`RemoteIPHeader X-Forwarded-For` plus
  `RemoteIPTrustedProxy <cdn ranges>`) so `REMOTE_ADDR` becomes the client and
  the overwrite above stays correct.
- **There is no built-in request-rate limiter.** `mod_ratelimit` caps bandwidth,
  not requests; per-route rate limiting needs `mod_qos`, `mod_security`, or the
  app-level limiter in [Security](security.md#login-throttling). `RequestReadTimeout`
  above only bounds a slow client.
- **`ProxyTimeout` is the upstream read timeout**, the equivalent of nginx's
  `proxy_read_timeout`. Raise it if a handler legitimately runs longer.

`RequestReadTimeout` is provided by `mod_reqtimeout`. The `MinRate` clause stops
a slow-drip client that would otherwise never trip the absolute timeout.

### Caddy

Caddy is the simplest option: it handles TLS, HTTP/2 and compression
automatically:

```
example.com {
    encode zstd gzip

    header {
        Strict-Transport-Security "max-age=31536000"
        X-Content-Type-Options    "nosniff"
        Referrer-Policy           "strict-origin-when-cross-origin"
    }

    # Keep this at or below Bialet's own -b cap.
    request_body {
        max_size 1MB
    }

    reverse_proxy 127.0.0.1:7001 {
        # Caddy *appends* to X-Forwarded-For by default. Bialet reads the first
        # entry as the client IP, so overwrite it with the address Caddy saw.
        # (Behind a CDN, use `trusted_proxies` instead of trusting the header.)
        header_up X-Forwarded-For {remote_host}
        header_up -Forwarded

        # Read the whole response (up to this size) before writing it to the
        # client, so a slow reader does not hold the only worker. Use a Caddy
        # build that provides `response_buffers` (older builds spelled it
        # `buffer_responses`).
        response_buffers 1MB

        # Bialet closes every response, so there is no upstream connection to
        # keep alive; do not reach for `transport http { keepalive ... }`.
        transport http {
            dial_timeout            5s
            response_header_timeout 60s
            read_timeout            60s
            write_timeout           60s
        }

        # A worker restarts on deploy and on a file change in dev. Retry for a
        # few seconds so those restarts are not 502s.
        lb_try_duration 5s
    }
}
```

Caddy does not buffer whole responses by default: it copies the body through a
small (32 KiB) buffer that is flushed as it fills, so a larger response streams
and a slow reader holds the worker for up to Bialet's 15 s per-response write
ceiling. `response_buffers` (older Caddy builds spelled it `buffer_responses`)
reads up to the given size from the backend before writing
to the client, which is what shields the single-threaded worker: keep the size
above your usual page; a body larger than it still streams. Do **not** set
`flush_interval -1`: that is the streaming behaviour, not the fix. It flushes
after every write and disables buffering entirely, which exists for
Server-Sent Events, not for a request/response backend.

Stock Caddy has no request-rate limiter either; per-route limits come from the
`caddy-ratelimit` module, or from the app-level limiter in
[Security](security.md#login-throttling).

### Public URLs behind a proxy

`Request.scheme` follows the first hop of `X-Forwarded-Proto` (or `Forwarded`),
and `Request.host`/`Request.baseUrl` use the **`Host`** header. The proxy must
therefore:

- set `X-Forwarded-Proto` to the scheme the client used, and drop a
  client-supplied `Forwarded` header (the sample nginx and Caddy configs above
  do both);
- forward the public `Host`, not the upstream address: nginx's
  `proxy_set_header Host $host`, Apache's `ProxyPreserveHost On`, or Caddy's
  default behaviour;
- **overwrite `X-Forwarded-For` with the address it saw, and nothing else.**
  Bialet reads the first entry as the client IP, which is what per-IP login
  throttling keys on. nginx's `$proxy_add_x_forwarded_for`, Apache's
  `%{HTTP:X-Forwarded-For}, %{REMOTE_ADDR}` and Caddy's default all *append*,
  so a client that sends its own `X-Forwarded-For` would choose the IP the
  limiter counts against. With one proxy in front, use
  `$remote_addr` / `%{REMOTE_ADDR}s` / `{remote_host}` as the samples do. With
  a CDN in front, trust only the CDN's ranges (nginx `set_real_ip_from` +
  `real_ip_header`, Apache `mod_remoteip` with `RemoteIPTrustedProxy`, Caddy
  `trusted_proxies`) and let the proxy derive the address.

Bialet deliberately never reads `X-Forwarded-Host`: it is just a request header
and any client can send one. Using it would let an attacker choose the hostname
in a password-reset link.

> ⚠️ **Host-header injection.** `Host` is still client-controlled. On a proxy
> that passes an arbitrary `Host` through, `Request.baseUrl` can return the
> attacker's domain. For canonical links, password-reset URLs, emails and cron
> jobs (where there is no request at all), set the origin explicitly:
>
> ```wren
> Config.set("BIALET_BASE_URL", "https://app.example.com")
> ```
>
> `Request.absoluteUrl` and `Request.fullUrl` then always use it. See
> [Configuration](configuration.md#public-base-url-bialet_base_url).

## Hardening the Proxy

The proxy is your first line of defense. A Bialet worker handles one request
at a time, so a slow or hostile client delays every request behind it.
Bialet's own header and body deadlines bound how long that can last, but the
proxy should still cap body size, enforce a shorter read deadline, and buffer
requests before they reach the worker.

Key directives, regardless of which proxy you run:

- **Cap the request body.** Bialet rejects request bodies larger than the
  `-b` limit (default 128 KB) with `413 Payload Too Large` *before* parsing
  them, so a body can never stall the Wren runtime. The effective cap is the
  smaller of `-b` and a memory-safe ceiling (`-m` / 512) so a body can never
  push the fork()ed child past its `RLIMIT_AS` budget (Linux; other platforms
  have no such budget, see Resource Limits), at the default 128 MB
  soft limit that ceiling is 256 KB, so the default `-b 128` is fully
  effective. Set the proxy's body limit to the smallest your
  app needs: 1 MB is a sane default for the proxy.
- **Set a body-read deadline.** Bialet already bounds this itself: 5 seconds
  for the whole header block and 30 seconds for the body, with each `recv()`
  capped at 5 seconds, after which the connection is dropped. A proxy-side
  timeout still helps because it rejects a stalled client before it reaches
  the worker: `client_body_timeout` in nginx, `RequestReadTimeout ... MinRate`
  in Apache.
- **Buffer the body at the proxy.** Read the full request before forwarding
  it, so the upstream socket is never held open by a slow client.
- **Bind Bialet to `127.0.0.1`** and only expose the proxy to the internet.
- **Deny private files at the proxy too.** Bialet already returns 403 for
  `_`/`.`-prefixed files, but blocking them at the proxy adds a second layer
  in case an application or symlink ever serves one (see [Security](security.md)).
  Keep `/.well-known/` open: ACME challenges and other RFC 8615 files live
  there, and Bialet serves that one dot-prefixed directory on purpose.
- **Never serve the app directory from the proxy.** It holds `.wren` source,
  the database and private files (see the pitfall under Static Files).

### nginx

```nginx
server {
    listen 80;
    listen [::]:80;
    server_name example.com;

    # Cap body size and enforce a total read deadline.
    client_max_body_size 1m;
    client_body_timeout 10s;

    proxy_request_buffering on;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    # Overwrite: see "Public URLs behind a proxy".
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header Forwarded "";

    # RFC 8615 files (ACME challenges, security.txt) stay reachable. `^~`
    # makes this prefix win over the regex below.
    location ^~ /.well-known/ {
        proxy_pass http://127.0.0.1:7001;
    }

    # Deny private files at the proxy (defense in depth).
    location ~ (^|/)[_.] {
        return 403;
    }

    # Everything else goes to Bialet. No `root` pointing at the app directory.
    location / {
        proxy_pass http://127.0.0.1:7001;
    }
}
```

Note: the `location ~ (^|/)[_.]` block matches any path segment that starts
with `_` or `.`, which covers `_db.sqlite3`, `_app/` and dotfiles such as
`.env`. If your app legitimately serves files with such names, drop this
block, but prefer renaming those files.

### Apache

```apache
<VirtualHost *:80>
    ServerName example.com

    # Cap body size (bytes) and set a total read timeout (needs mod_reqtimeout).
    LimitRequestBody 1048576
    RequestReadTimeout header=20-40,MinRate=500 body=30,MinRate=500

    # Gzip text types. Fonts, images and video are compressed already.
    <IfModule mod_deflate.c>
        AddOutputFilterByType DEFLATE text/html text/css text/plain text/xml
        AddOutputFilterByType DEFLATE application/json
        AddOutputFilterByType DEFLATE text/javascript application/javascript
        AddOutputFilterByType DEFLATE application/wasm image/svg+xml
    </IfModule>


    # Deny private files at the proxy (defense in depth): any path segment
    # starting with "_" or ".", except the RFC 8615 /.well-known/ directory.
    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\.well-known/
    RewriteRule (^|/)[_.] - [F,L]

    # Every request goes to Bialet. No DocumentRoot pointing at the app directory.
    ProxyPreserveHost On
    RequestHeader set X-Forwarded-Proto expr=%{REQUEST_SCHEME}
    # Overwrite: see "Public URLs behind a proxy".
    RequestHeader set X-Forwarded-For "%{REMOTE_ADDR}s"
    RequestHeader unset Forwarded
    ProxyPass / http://127.0.0.1:7001/
    ProxyPassReverse / http://127.0.0.1:7001/
</VirtualHost>
```

`RequestReadTimeout` is provided by `mod_reqtimeout`, enabled with
`a2enmod reqtimeout`. The `MinRate` clause stops a slow-drip client that would
otherwise never trip the absolute timeout.

### Caddy

Caddy does not have a per-location body-size directive, but you can cap
request bodies with a request matcher:

```
example.com {
    encode gzip zstd


    @private {
        path_regexp private (^|/)[_.]
        not path /.well-known/*
    }
    respond @private 403

    reverse_proxy 127.0.0.1:7001 {
        # Overwrite: see "Public URLs behind a proxy".
        header_up X-Forwarded-For {remote_host}
        header_up -Forwarded

        # Shield the worker from slow readers; see the Caddy section above.
        # Needs a build that provides `response_buffers`.
        response_buffers 1MB
    }
}
```

Caddy reads request bodies before proxying by default. For a total body
deadline, front Caddy with a timeout-capable proxy or enforce it at the app
level.

## Cloudflare Tunnel (Alternative)

If you do not control a server or a domain, [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/)
exposes a local Bialet server over a public HTTPS URL **without opening a
port, configuring a proxy, or buying DNS**. `cloudflared` keeps an outbound
connection to Cloudflare's edge; requests arrive at your machine through that
tunnel. Cloudflare terminates TLS and buffers slow clients, which covers most
of what a reverse proxy does.

Install `cloudflared` ([official packages](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/)):

```bash
sudo apt-get install -y cloudflared
```

Start Bialet bound to localhost, then point a quick tunnel at it:

```bash
bialet -p 7001 /www/myapp
cloudflared tunnel --url http://127.0.0.1:7001
```

`cloudflared` prints a `https://<random>.trycloudflare.com` URL. Open it and
your app is live. No account, no configuration.

> **Pitfall: the URL is temporary.** A quick tunnel dies when `cloudflared`
> stops, and the next run gets a **new** random hostname. Fine for demos and
> previews; useless as a stable endpoint.

For a stable hostname you need a [named tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/get-started/create-remote-tunnel/),
which requires a Cloudflare account and a domain on their DNS:

```bash
cloudflared tunnel login
cloudflared tunnel create myapp
cloudflared tunnel route dns myapp app.example.com
cloudflared tunnel run --url http://127.0.0.1:7001 myapp
```

A named tunnel persists across restarts and can run as a systemd unit with
`cloudflared service install`.

Security notes that still apply:

- **Bind Bialet to `127.0.0.1`.** The tunnel forwards to localhost; do not
  add `-h 0.0.0.0`. Only Cloudflare's edge ever talks to your server.
- **Cap the request body.** Cloudflare does not enforce a body-size limit for
  you. Keep Bialet's `-b` default (128 KB) or lower it.
- **Private files are still private.** Bialet returns 403 for `_`/`.`
  prefixed files; a tunnel does not change that.

## Running Bialet as a Service

### systemd (Ubuntu / Debian)

Create a unit file to keep Bialet running and auto-start on boot.

First, create a group service (optional: useful if you run multiple apps):

**`/etc/systemd/system/bialet.service`**

```ini
[Unit]
Description=Bialet group

[Service]
Type=oneshot
ExecStart=/bin/true
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
```

Then create one unit per app:

**`/etc/systemd/system/example.com.service`**

```ini
[Unit]
Description=example.com in Bialet
PartOf=bialet.service
After=bialet.service

[Service]
User=bialet
Group=bialet
UMask=0077
WorkingDirectory=/www/example.com
ExecStart=bialet -h 127.0.0.1 -p 7001 -m 1024 -M 2048 -l /var/log/bialet/example.com.log -d /www/example.com.sqlite /www/example.com
Restart=on-failure
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/www /var/log/bialet

[Install]
WantedBy=bialet.service
```

The unit runs the worker as an unprivileged user and binds loopback, so the
reverse proxy is the only way in. Create that user once, for every app:

```bash
sudo useradd --system --home /www --shell /usr/sbin/nologin bialet
```

Enable and start:

```bash
sudo mkdir -p /var/log/bialet /www/example.com
sudo chown -R bialet:bialet /www /var/log/bialet
sudo systemctl daemon-reload
sudo systemctl enable bialet.service example.com.service
sudo systemctl start bialet.service example.com.service
```

### Multiple Apps on One Server

Run each app on a different port and proxy by hostname:

```bash
bialet -p 7001 /www/site-a     # proxied from site-a.com
bialet -p 7002 /www/site-b     # proxied from site-b.com
```

Point each nginx `proxy_pass` / Apache `ProxyPass` / Caddy `reverse_proxy` to
the matching port.

## Docker

Run the published [`bialet/bialet`](https://hub.docker.com/r/bialet/bialet) image
directly with [Docker](https://docs.docker.com/):

```bash
docker run -t -p 127.0.0.1:7001:7001 --user "$(id -u):$(id -g)" \
  -v "$PWD":/var/www bialet/bialet
```

The `-t` flag allocates a pseudo-TTY so the server's logs are colored. Drop it
if you want plain, uncolored output.

The image has no `USER` of its own, so add `--user` as above: the worker then
writes `_db.sqlite3` as you instead of root. The `127.0.0.1:` prefix publishes
the port on loopback only; terminate TLS at the reverse proxy and proxy to
`127.0.0.1:7001`. Publishing `-p 7001:7001` instead exposes plaintext HTTP on
every host interface.

The image serves the current directory, which is mounted at `/var/www`.

### Customizing the Application Directory

To serve a different directory, mount it at `/var/www`:

```bash
docker run -t -p 127.0.0.1:7001:7001 --user "$(id -u):$(id -g)" \
  -v /path/to/app:/var/www bialet/bialet
```

### Changing the Default Port

The application listens on port `7001` inside the container. To expose a
different host port, use `-p`:

```bash
docker run -t -p 127.0.0.1:8080:7001 --user "$(id -u):$(id -g)" \
  -v "$PWD":/var/www bialet/bialet
```

(sqlite-wal-mode-production)=
## SQLite WAL Mode (Production)

Enable WAL with the `-w` flag:

```bash
bialet -w -p 7001 /www/myapp
```

### What Is WAL?

WAL (Write-Ahead Logging) is an alternative journal mode for SQLite.
Instead of writing changes directly to the main database file, SQLite
appends them to a separate `-wal` file first, then periodically merges
them back (a process called *checkpointing*).

### Why It Matters for a Web Server

By default, SQLite uses a *rollback journal*. In that mode, **readers block
writers and writers block readers**. On a web server handling concurrent
requests, this means:

- A page loading data (`SELECT`) blocks a form submission (`INSERT`)
- Two simultaneous form submissions queue up behind each other
- Under any real traffic, you get `SQLITE_BUSY` errors

WAL fixes this by decoupling reads from writes:

|                     | Rollback Journal (default) | WAL mode (`-w`)     |
|---------------------|---------------------------|---------------------|
| Readers vs. writers | Block each other          | Work concurrently   |
| Multiple readers    | OK                        | OK                  |
| Multiple writers    | One at a time (queued)    | One at a time (queued) |
| Write performance   | Baseline                  | Often faster        |

In practice, this means a user submitting a comment form won't stall another
user browsing the page, and your cron tasks (which may write to the DB) won't
interfere with normal traffic.

### Disk Footprint

WAL mode creates two extra files alongside your database:

- `_db.sqlite3-wal`: the write-ahead log (grows during writes)
- `_db.sqlite3-shm`: shared memory index (small, fixed size)

The WAL file shrinks automatically on checkpoint. For most apps, it stays
under a few megabytes.

### When You Can Skip It

WAL is not strictly necessary if:

- Your app is read-only or single-user
- Traffic is extremely low (a handful of requests per minute)
- You're prototyping locally

For anything serving real users, enable it with `-w`. The overhead is
negligible and the concurrency benefit is immediate.

## Server Resource Limits

Use CLI flags to constrain resources per app:

| Flag | Description            | Default | Example          |
|------|------------------------|---------|------------------|
| `-m` | Soft memory limit (MB) | 128     | `-m 1024`        |
| `-M` | Hard memory limit (MB) | 256     | `-M 2048`        |
| `-c` | Soft CPU time limit (s) | 3600   | `-c 600`         |
| `-C` | Hard CPU time limit (s) | 7200   | `-C 900`         |
| `-b` | Max request body (KB)  | 128     | `-b 512`         |
| `-u` | Max per-file upload    | 4 MB    | `-u 8MB`         |
| `-w` | SQLite WAL mode        | off     | `-w`             |

`-m` and `-M` are enforced only on Linux, where the HTTP child runs under
`RLIMIT_AS`. On macOS and Windows Bialet prints a warning when you set them and
runs without a memory ceiling; use the container or service manager to cap
memory there.

The request-body cap is the smaller of `-b` and the memory-safe ceiling
(`-m` / 512, about 256 KB at the default 128 MB soft limit). Bodies over the
cap are rejected with `413` before parsing; raising `-m` raises the ceiling.

`-c` and `-C` are CPU **seconds**, not percentages. The soft limit sends
`SIGXCPU`, the hard limit sends `SIGKILL`, and the supervising parent restarts
the HTTP child either way, which drops the bytecode cache and every open
connection. Keep them well above a normal workload's total CPU use; use `0` for
no limit (the shell's `ulimit -t` still applies).

`-c`/`-C` count CPU time for the worker's whole life, so one stuck handler can
run until the worker's budget is gone. `--request-timeout SECONDS` bounds a
single handler by wall clock instead: when it expires the worker is terminated
and restarted, and only that request is lost. It is off by default because a
long report or export can legitimately need more than a page request; set it a
little above your slowest real handler. It times handler execution, not the
request read or the response write. It is POSIX only: on Windows the timer does
not exist and there is no supervisor to restart the worker, so the flag is
ignored and prints a warning at startup.

Uploads are capped by `-u` and must also fit inside the body cap, so the
effective per-file limit is the smaller of the two minus ~8 KB of multipart
framing, about 120 KB at the defaults. Raise `-b` (and `-m` when the ceiling
binds) together with `-u` to allow large files. See
[File Size Limits](file.md). SQLite foreign keys (`-f`) and synchronous mode
(`-s`) are also startup flags; see [Upload and SQLite Tuning](usage.md).

Example for a production app:

```bash
bialet -p 7001 -m 1024 -M 2048 -c 600 -C 900 -w -b 1100 -u 1MB \
  -l /var/log/bialet/app.log /www/myapp
```

Raises the default body cap so the app accepts uploads up to ~1 MB; drop
`-b`/`-u` if it does not handle uploads at all.

## Backups

The database is one file, which makes backup a solved problem as long as you
copy it consistently. Uploads live in the database too (see
[Files](file.md)), so one backup captures everything the app owns.

**While the server is running**, use SQLite's online backup, which takes a
consistent snapshot without blocking requests:

```bash
sqlite3 /www/myapp/_db.sqlite3 ".backup '/var/backups/myapp-$(date +%F).sqlite3'"
```

Run it from cron once a night, keep a week of files, and copy them off the
server. A backup you have never restored is a guess: restore one into a scratch
directory and run `sqlite3 backup.sqlite3 '.tables'` and a `SELECT COUNT(*)`
on a table you care about.

**With the service stopped**, copying the file is safe. If you copy by hand
while it runs, you must take `_db.sqlite3`, `_db.sqlite3-wal`, and
`_db.sqlite3-shm` together; a lone `_db.sqlite3` can be missing the writes
still in the WAL. Deleting the `-wal`/`-shm` files without checkpointing
loses them.

To restore, stop Bialet, replace `_db.sqlite3` with the backup, remove any
stale `-wal`/`-shm` files, start Bialet, and load a page that reads the
restored tables. Migrations do not run backwards, so restoring the database
is the rollback for a bad migration. A migration that fails now rolls back as a
unit, leaving no partial schema to clean up, unless it opted out with
`Db.migrate(name, sql, false)`.

## Upgrades and Rollback

Application code needs no restart (see [No Restart Needed on
Deploy](#no-restart-needed-on-deploy)). The binary does: stop the service,
replace it, start it.

1. **Back up first**: the database as above. A binary rollback cannot undo a
   migration that already ran. A migration that fails rolls back before the
   process exits, so the database keeps the schema the backup holds.
2. **Keep the previous binary**: `cp bialet bialet.prev` before replacing it,
   or keep one directory per version and point `ExecStart=` at a symlink.
3. **Replace atomically**: write the new binary next to the old one and
   `mv` it into place. Overwriting a running executable in place corrupts it
   on some platforms and leaves the service unable to restart.
4. **Restart**: `systemctl restart bialet`, then check the logs and one real
   page, not just `/`.

To roll back, restore `bialet.prev`, start it, and restore the database backup
taken before the upgrade if the new version migrated the schema. Reverting the
app directory alone is not enough when a migration has run.

## Quick Deploy Checklist

1. **Copy the binary**: `scp bialet user@host:/usr/local/bin/`
2. **Copy your app**: `scp -r *.wren static/ user@host:/www/myapp/`
3. **Set up the reverse proxy**: nginx, Apache, or Caddy (see above),
   including the body-size cap, read timeout, and private-file deny from the
   hardening section
4. **Create the systemd unit**: so it starts on boot and restarts on crash
5. **Point your DNS**: A/AAAA record to your server's IP
6. **Add TLS**: Let's Encrypt via certbot (nginx/Apache) or Caddy's auto-TLS
7. **Schedule a backup**: the `.backup` command above, nightly, off the box
8. **Restore one backup**: before you need it, into a scratch directory
