# Security

Bialet keeps the framework small, and that extends to security: `{{ }}`
interpolation escapes output by default, and there is no ORM hiding your SQL:
you write the queries yourself. The sharp edges are explicit and few. This page
is the central reference for keeping a Bialet app safe.

Three rules cover most real-world damage:

1. **Trust `{{ }}` to escape untrusted output**: interpolation escapes by
   default. Mark intentionally-raw HTML with `HtmlNode` or `.raw`.
2. **Parameterize SQL**: never build a query from string concatenation.
3. **Validate state-changing requests**: check `Session.csrfOk` on POSTs.

## Built-in Protections

| Protection | Where | Notes |
|------------|-------|-------|
| Parameterized SQL | Backtick Query objects | String interpolation is rejected by the compiler |
| HTML escaping | `{{ }}` interpolation | Automatic; HTML literals and `HtmlNode` stay raw |
| CSRF tokens | `Session.csrf` / `Session.csrfOk` | Constant-time comparison |
| HttpOnly + SameSite cookies | `Cookie.set` defaults | `Secure` added automatically behind TLS |
| Private file blocking | Server | `_` and `.` prefixed files return 403 (the public `.well-known/` subtree is the one exception) |
| Loopback-only health | Server | `/_health` answers only to a `127.0.0.0/8` peer with a loopback `Host` |
| PBKDF2 password hashes | `Util.hash` / `Util.verify` | 600,000 iterations, per-password salt; never store plaintext |
| Constant-time compare | `Util.secureEquals` | Used by `csrfOk`, available to you |

## Cross-Site Scripting (XSS)

The `{{ }}` interpolation **escapes HTML by default**. Any plain value you
interpolate (a string from user input, the database, or a URL parameter) is
escaped before it reaches the page, in attribute values as well as element
bodies:

```wren
var userInput = "<script>alert('xss')</script>"

var safe = <p>{{ userInput }}</p>
// Renders: <p>&lt;script&gt;alert(&#x27;xss&#x27;)&lt;/script&gt;</p>
```

Escaping replaces `&`, `<`, `>`, `"`, and `'` with their HTML entities. The
standalone helper `Util.htmlEscape(str)` returns the same result:

```wren
var escaped = Util.htmlEscape(userInput)
```

> ⚠️ Pitfall: escaping is for HTML text and quoted attribute values, and it is
> **not** enough in these places:
>
> - **Unquoted attributes.** `<input value={{ x }}>` with
>   `x = "x onfocus=alert(1) autofocus"` becomes `value=x onfocus=...`: the
>   space ends the value and the browser sees two more attributes. Always quote
>   (`value="{{ x }}"`).
> - **JavaScript and CSS.** A `{{ x }}` inside `onclick="go('{{ x }}')"` is
>   HTML-escaped, then the browser **decodes** the entities before running the
>   script, so `');alert(1);//` executes. Do not build script from interpolated
>   data; put the value in a `data-` attribute and read it with
>   `dataset`.
> - **URLs.** `href="{{ x }}"` with `javascript:` is still a script URL. An app
>   that lets a user choose a link target has to validate the scheme itself;
>   template escaping will not.

> ⚠️ Pitfall: **Do not add `.safe` inside `{{ }}`.** Since interpolation
> already escapes, `{{ userInput.safe }}` escapes the text twice
> (`&amp;lt;` instead of `&lt;`). Drop `.safe` from templates.

### Intentionally raw HTML

Values that are already rendered HTML are marked with an `HtmlNode` and are
left untouched by interpolation:

- **HTML string literals**: `<div>...</div>` evaluates to an `HtmlNode`.
- **Nested `{{ }}` blocks**: their result is an `HtmlNode`, so nesting
  `{{ outer }}` around inner markup does not double-escape it.
- **`.raw`**: `"<b>bold</b>".raw` marks a string as safe HTML.
- **`HtmlNode.new(...)`**: wrap a runtime string explicitly.

```wren
var userText = "<script>alert('xss')</script>"
var card = <div class="card"><p>kept <b>raw</b></p></div>
var safeMarkup = "<em>raw</em>".raw

<p>{{ userText }}</p>    // escaped
<p>{{ card }}</p>        // rendered as written
<p>{{ safeMarkup }}</p>  // rendered as written

// A string that really does contain markup must be marked safe:
var html = "<b>bold</b>".raw
<p>{{ html }}</p>
```

Sequences are flattened by interpolation, so building a list of fragments
with `map` escapes each item's user data while keeping the surrounding
markup:

```wren
var items = ["<b>a</b>", "b"]
<ul>{{ items.map{|x| <li>{{ x }}</li> } }}</ul>
// <li>&lt;b&gt;a&lt;/b&gt;</li><li>b</li>
```

> ⚠️ Pitfall: `HtmlNode` and `.raw` assert that the string is already safe.
> They do not sanitize JavaScript, CSS, or URLs. Never interpolate untrusted
> input into a `<script>` block or a `javascript:` URL, restructure the page
> so it cannot happen.

### Markdown rendering

The built-in Markdown parser escapes HTML **only inside code blocks and inline
code**. Raw HTML in paragraphs, headings, and lists passes through unescaped,
so rendering untrusted input with `Markdown.html()` can still produce XSS:

```wren
// WRONG: raw HTML passes through to the output
var content = Markdown.html("<script>alert('xss')</script>")
```

Link and image URLs are restricted to `http`, `https`, `mailto`, `tel`, `ftp`
and relative references; a script-capable scheme such as
`[x](javascript:alert(1))` is dropped and only the label is rendered.

Render only Markdown you trust, or sanitize the output before serving it. See
the [Markdown](markdown.md) guide for the full syntax and security notes.

## SQL Injection

Backtick Query objects use **prepared statements** with `?` placeholders.
The query string and the values are sent to SQLite separately, so values
cannot change the structure of the SQL.

```wren
// CORRECT: parameterized
`SELECT * FROM users WHERE name = ? AND active = 1`.fetch(name)

// CORRECT: multiple parameters
`INSERT INTO messages (text, session) VALUES (?, ?)`.query(msg, Session.id)

// WRONG: never build SQL from strings
`SELECT * FROM users WHERE name = '%(name)'`.fetch
```

You cannot concatenate or interpolate into a backtick Query object: the
compiler rejects it. That constraint removes the most common injection path
entirely. Stay inside it.

Two places tempt people out of it:

- **Dynamic `ORDER BY` columns.** Column names cannot be placeholders. Use
  the `order()` method with an allow-list of column names:

  ```wren
  `SELECT * FROM products`.order("price", "ASC",
      ["price", "name", "createdAt"], 50).fetch
  ```

- **`LIMIT` / `OFFSET`.** These accept only integers. Parameterize them:
  never concatenate user input:

  ```wren
  `SELECT * FROM products LIMIT ? OFFSET ?`.fetch([limit, offset])
  ```

> ⚠️ Pitfall: database values come back as strings. Before using one as a
> number, convert with `Num.fromString(...)` or `query.num`. This is a
> correctness concern, but it also stops "it works when I type a number"
> bugs from becoming injection-adjacent string handling.

See the [Database](database.md) and [Advanced Routing](advanced-routing.md) guides for more
Query examples.

## CSRF Protection

Bialet ships built-in CSRF tokens via `Session`. A token is generated per
session, stored server-side, and rendered as a hidden form field. On
submission, the token in the request is compared against the stored token
using `Util.secureEquals`: a constant-time comparison that does not leak
timing information.

```wren
var session = Session.new()
var verified

if (Request.isPost) {
  verified = session.csrfOk
  if (verified) {
    `INSERT INTO messages (text) VALUES (?)`.query(Request.post("msg") || "")
  }
}

return <form method="POST">
  {{ session.csrf }}
  <input name="msg">
  <button>Submit</button>
</form>
```

- `Session.csrf` returns a `<input type="hidden" name="_bialet_csrf" ...>`
  field. Put it inside every form that changes state.
- `Session.csrfOk` returns `true` when the submitted token matches the stored
  one. Check it on every POST (and PUT/DELETE via `Request.method`).

> ⚠️ Pitfall: the session cookie is `SameSite=Lax`, which already stops most
> cross-site POSTs. Do not treat that as enough. SameSite is advisory
> (older browsers ignore it) and it does nothing for same-site subdomain
> attacks. Keep the explicit token check on any form that writes data.

## Sessions & Cookies

Cookies set through `Cookie.set` get secure defaults:

| Attribute   | Default    | Notes                                      |
|-------------|----------- |--------------------------------------------|
| `Path`      | `/`        |                                            |
| `HttpOnly`  | `true`     | Not readable from JavaScript               |
| `SameSite`  | `Lax`      | Blocks most cross-site cookie sending      |
| `Secure`    | auto       | Added when the request arrives over HTTPS  |

You can override any of these by passing an options map, for example
`Cookie.set("pref", "dark", {"SameSite": "Strict"})`. Option names are
case-insensitive. Be careful overriding `HttpOnly` or `Secure`, both are there
for a reason.

`Secure` is decided from the request's `X-Forwarded-Proto`, which a client can
set unless the proxy overwrites it. Behind a TLS-terminating proxy that does not
guarantee the header, mark every cookie Secure explicitly:

```wren
Cookie.forceSecure = true
```

### Regenerate the session id on login

The session id is adopted only when this server issued it: an identifier that
looks well formed but has no rows in `BIALET_SESSION` is discarded and replaced
with a fresh one. Planting `BIALETSESSID=AAAA` before login therefore does not
attach the victim to the attacker's session.

Rotating after login is still worth doing. It makes the pre-login identifier
worthless and is what the documented login handler does:

```wren
if (Util.verify(password, user["password"])) {
  Session.rotate()                 // before any authenticated write
  Session.new().set("user_id", user["id"])
  return Response.redirect("/dashboard")
}
```

`Session.rotate()` deletes the old id's rows, mints a fresh 40-character id, and
sets the cookie. Only an id this server issued is ever adopted, so guessing one
is worthless; planting a *real* identifier (cookie tossing from a sibling host,
a shared domain) still attaches the victim to that session, which is what
`rotate()` stops. Without it an anonymous session (a cart, a CSRF token issued
before login) is carried into the logged-in one.

Sessions are stored in SQLite in the `BIALET_SESSION` table. The session
cookie (`BIALETSESSID` by default) holds only a 40-character random ID; all
data lives server-side. Clear a session with `Session.destroy()`.

Call `Session.rotate()` when a user signs in, before storing their id: it
issues a new identifier and deletes the old one, so a session id an attacker
planted before login does not become authenticated. The [inventory
example](examples/inventory/login.wren) shows the full login handler.

The table is keyed on `(id, key)`: `Session.set` replaces the row for a key
instead of appending, and `Session.get` always returns the latest value
written. Older databases that lack the primary key are rebuilt in place on
startup.

Because an id is adopted only when it was issued, the first request without a
session cookie writes one small row (`_bialet_issued`) before a session can be
used. Anonymous pages that touch the session, including `Session.csrf` on a
form, therefore perform one SQLite write for a cookie-less visitor; a request
that already has its cookie does not. The sweep in `Session.sweep_` caps the
table and expires idle ids.

> ⚠️ Pitfall: `Request.post(name)` returns `null` when the key is missing.
> Calling string methods on it crashes the request. Always guard with `|| ""`
> or a null check:

> ```wren
> var msg = Request.post("msg") || ""
> ```

Cookie names and values are validated (`Util.cookieToken`,
`Util.cookieValue`) and reject characters that could break out of the
`Set-Cookie` header, so a user-controlled value cannot inject headers.

## Password Storage

Use `Util.hash` and `Util.verify` instead of rolling your own:

```wren
var stored = Util.hash(password)           // store this in the database
var ok     = Util.verify(password, stored) // true if the password matches
```

`hash` returns a self-describing string:

```text
pbkdf2$600000$<32 hex salt>$<64 hex hash>
```

That is PBKDF2-HMAC-SHA256 with 600,000 iterations and a fresh 16-byte random
salt per password, the OWASP 2023 floor for that construction. The salt makes
identical passwords store different values, and the iteration count travels
inside the value, so it can be raised later without invalidating rows already
written. `verify` parses the three fields back out; store the whole string and
nothing else.

### What 600,000 iterations cost

Measured with `make` (clang, `-O2`) on an Apple M3: **about 100 ms per `hash`
and per `verify`**. That is the point. An attacker who steals `_db.sqlite3` pays
the same ~100 ms per guess, so an offline dictionary attack against a decent
password stops being cheap. `verify` reads the iteration count from the stored
value, so raising or lowering it needs no migration.

Two consequences you have to design around:

- **Only login and registration pay it.** A worker serves one request at a time,
  so those 100 ms are 100 ms in which nobody else is served. Hashing 50 users in
  a loop is a 5-second stall, not a 5-second startup; seed users once, not on
  every request.
- **An unthrottled login endpoint is a CPU-exhaustion vector.** Every verified
  attempt burns ~100 ms. Throttle it ([below](#login-throttling)).

> ⚠️ Pitfall: `user && Util.verify(password, user["password"])` is a username
> oracle. When the user does not exist the `&&` short-circuits and the request
> returns in about a millisecond; when it does, the KDF runs for ~100 ms, and the
> difference tells an attacker which addresses are registered. If usernames are
> secret, verify against a fixed dummy hash on the miss so both paths cost the
> same:
>
> ```wren
> var DUMMY = "pbkdf2$600000$43c091ff44934c13a9e95332a26d058c$b980f3135aaabe051d8e26c914ba98df7349403113c425c6bee9eb22f126ae9a"
> var stored = user ? user["password"] : DUMMY
> var ok = Util.verify(password, stored) && user
> ```

> ⚠️ Pitfall: do not lower the iteration count because login *feels* slow. Fewer
> attempts is the fix; a cheaper hash is not. A hash that takes an attacker a
> second to crack is not protecting anything.

`Util.hash(null)` aborts: an absent form field must not silently become the
four-character password `"null"`. `Util.verify(null, anyHash)` returns `false`
instead of aborting, because `Request.post` returns `null` for a missing field
and a failed login is a 401, not a 500.

A build without OpenSSL cannot do PBKDF2: `hash` falls back to the legacy salted
DJB2 format, and `verify` still accepts the older `hash$salt` and
`<sha256>/<salt>` shapes so a database can move between builds. Do not run a
build without OpenSSL for anything a stranger can log into.

### Login Throttling

The ~100 ms per attempt is unavoidable, so cap the number of attempts. Count
them in the database, not in a module variable: several workers share one SQLite
file, and an in-memory counter gives an attacker one budget per worker and forgets
everything on reload.

```wren
// _migration.wren
Db.migrate("login attempts", `
  CREATE TABLE IF NOT EXISTS login_attempts (
    key TEXT NOT NULL,
    at  INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS login_attempts_at ON login_attempts (at)
`)
```

```wren
class LoginAttempts {
  static window_ { 15 * 60 }  // seconds a failure is remembered
  static max_ { 5 }           // failures allowed per key and window

  // Key on the account *and* the client: one noisy client cannot lock out
  // everybody, and one account cannot be hammered from many clients. Behind a
  // proxy, X-Forwarded-For is only trustworthy if the proxy overwrites it.
  static key(email) {
    var ip = Request.header("x-forwarded-for", "unknown").split(",")[0].trim()
    return "%(email.lower)|%(ip)"
  }

  static allowed(key) {
    var row = `SELECT COUNT(*) AS n FROM login_attempts
               WHERE key = ? AND at > ?`.first(key, Date.now.unix - window_)
    return Util.toNum(row["n"]) < max_
  }

  static fail(key) {
    `INSERT INTO login_attempts (key, at) VALUES (?, ?)`.query([key, Date.now.unix])
    `DELETE FROM login_attempts WHERE at < ?`.query([Date.now.unix - 86400])
  }

  static clear(key) {
    `DELETE FROM login_attempts WHERE key = ?`.query([key])
  }
}
```

Check the budget **before** the expensive `Util.verify`, and clear it on success:

```wren
if (Request.isPost) {
  var email = (Request.post("email") || "").lower
  var key = LoginAttempts.key(email)
  if (!LoginAttempts.allowed(key)) {
    return Response.end(429, "Too many attempts", "Try again in a few minutes.")
  }
  var password = Request.post("password") || ""
  var user = `SELECT * FROM users WHERE email = ?`.first(email)
  // DUMMY is the fixed hash from the username-oracle note above.
  var stored = user ? user["password"] : DUMMY
  if (user && Util.verify(password, stored)) {
    LoginAttempts.clear(key)
    Session.rotate()
    // ... authenticated work
    return Response.redirect("/dashboard")
  }
  LoginAttempts.fail(key)
  error = "Invalid email or password."
}
```

- The over-budget path answers `429` without touching the KDF, so a flood costs
  one indexed `SELECT` per request instead of 100 ms.
- Because the key includes the client, exhausting the budget locks that client
  out, not the account globally. Users behind one NAT share a budget; raise
  `max_` if that matters more than the tighter bound.
- The expired-row `DELETE` runs on each failure (rare by construction) and
  uses the `at` index, so the table stays small without a cron job.

## Secure Configuration & Deployment

### Encrypted Values at Rest

`_db.sqlite3` is one file. It gets copied to backups, restored on staging
machines, and pulled onto laptops. Secrets stored there in plain text travel with
it. `Config.encrypt` and `Util.encrypt` store AES-256-GCM ciphertext instead:

```wren
Config.encrypt("stripe_key", "sk_live_...")   // row holds bgcm1$...
Config.decrypt("stripe_key")                  // sk_live_...
```

**The key must not live in the database.** A key in `BIALET_CONFIG`, in a
migration, or seeded with `bialet -r` protects nothing: whoever takes the
database gets the ciphertext and the key that opens it. Bialet therefore reads
the key from a file outside the app root:

```bash
openssl rand -hex 32 > /etc/myapp/secret.key
chmod 600 /etc/myapp/secret.key
bialet -k /etc/myapp/secret.key /www/myapp
```

The file holds either 64 hex characters (used directly as the AES-256 key) or
a passphrase of at least 16 bytes, which is stretched with PBKDF2-HMAC-SHA256
(600,000 iterations) and a per-message random salt. Prefer the raw key: `openssl rand -hex 32`, a
systemd `LoadCredential=`, a Docker secret, or a Kubernetes Secret all produce
one, and the passphrase path costs a few hundred milliseconds per call.

`-k` is refused at startup when the file is missing, is not a regular file, is
empty or shorter than 16 bytes, is larger than 4 KB, contains a NUL byte, or
resolves inside the app root:
the tree that gets copied along with the database. A key file readable by
group or others still starts the server, but prints a warning to stderr.
Leading and trailing whitespace is trimmed, so a passphrase cannot begin or end
with one; use the hex form if that matters.

The same file works for values you keep in your own tables:

```wren
var sealed = Util.encrypt(row["api_token"], "passphrase")
var token = Util.decrypt(row["api_token"], "passphrase")
```

Be precise about what this buys:

| An attacker has | Result |
| --- | --- |
| a copy of `_db.sqlite3` (backup, snapshot, stray download) | ciphertext only |
| write access to `_db.sqlite3` | cannot forge a value (the GCM tag fails) but can delete rows, roll a value back to an earlier ciphertext, or swap ciphertext between columns that share a key |
| a shell as the Bialet user, while it runs | plaintext: it can read the key file, inspect the process, or just call `Config.decrypt` |
| the key file | plaintext for every copy of the database built with it |

So encryption at rest protects the *file*, not the running service. It is the
right control for backups, snapshots, and environments that copy production
data; it does nothing against a compromised host. Isolate the key by ownership
and mount it read-only where you can.

`Config.encrypt` also binds the config key name into the GCM tag. Copying an
encrypted row to a different key (for example, moving the admin credential into
a field rendered on a public page) makes `Config.decrypt` return `null` rather
than hand back a value in the wrong place.

There is no automatic key rotation. Envelopes record their own parameters
(`bgcm1$<iterations>$<salt>$<iv>$<ciphertext+tag>`), so rotating means
decrypting with the old key, encrypting with the new one, updating the row, and
only then replacing the key file. Re-encrypt rather than reusing an envelope.

Decryption runs whatever KDF cost the envelope asks for (up to ten million
iterations), so never pass `Util.decrypt` a value an attacker controls together
with a server-side secret: each attempt costs a fraction of a second of the
single worker. Decrypt values you wrote, and check where they came from.

`Config.decrypt` and `Util.decrypt` return `null` for a wrong key, a modified
value, a truncated value, and a value that was never encrypted. They do not
distinguish those cases, so a caller cannot use the failure as an oracle.

> ⚠️ Pitfall: `Config.encrypt` writes the ciphertext, then you read it back with
> `Config.decrypt`. `Config.get` returns the envelope, not the plaintext. Code
> that logs `Config.get` for debugging is logging ciphertext (harmless), but
> code that starts with `Config.get` where it needs a secret is a bug.

> ⚠️ Pitfall: encryption requires an OpenSSL 1.1+ build. Without it,
> `Util.encrypt` and `Config.encrypt` raise a runtime error instead of falling
> back to something weaker. Check `Secret.available` and your startup logs if a
> value unexpectedly fails to encrypt.

### TLS

Bialet speaks **HTTP/1.1** (one request per connection, `Connection: close`)
and has no native HTTPS. Run it behind a reverse proxy (nginx, Apache, or
Caddy) for TLS. This is the recommended production setup, and it also lets
you bind Bialet to `127.0.0.1` so only the proxy talks to it. See
[Deployment](deployment.md) for configs.

When requests arrive through a proxy, Bialet detects HTTPS from the
`X-Forwarded-Proto` / `Forwarded` headers. That is how the `Secure` cookie
attribute is decided. Only set those headers from a proxy you trust: never
forward user-supplied ones unchanged.

### Reverse Proxy Hardening

Each Bialet worker serves one connection at a time in a blocking loop, so a
single slow or hostile client delays every request behind it. The reverse
proxy is the layer that protects it from hostile clients; run several workers
behind it when you need more concurrency (see
[Deployment](deployment.md#scaling-multiple-workers-on-one-host)).
Configure the proxy to:

- **Cap the request body.** Bialet rejects bodies over its own cap with `413`
  before parsing: the cap is the smaller of `-b` (default 128 KB) and a
  memory-safe ceiling set by `-m` (soft limit / 512). Keep these defaults for
  forms that send only fields; raise them only when your app genuinely accepts
  large uploads, and raise `-u` (the per-file upload cap) alongside: the
  effective upload limit is the smaller of `-u` and the body cap minus ~8 KB
  of multipart framing. At the proxy, set `client_max_body_size` (nginx),
  `LimitRequestBody` (Apache), or an equivalent to match your app's real
  upload limit: a cap *above* it lets oversized bodies reach the
  framework's own check, and a cap *below* it breaks legitimate uploads.
- **Enforce a total body-read deadline.** Bialet already bounds the header
  block at 5 seconds and the body at 30 seconds, with each `recv()` capped at
  5 seconds, then drops the connection. Set a proxy-side read timeout as well
  so stalled uploads are rejected before they reach the worker
  (`client_body_timeout` in nginx, `RequestReadTimeout ... MinRate` in
  Apache).
- **Buffer the full request before forwarding** (`proxy_request_buffering on`
  in nginx; the default in most proxies). This keeps a slow client from
  holding the upstream socket.
- **Deny private files at the proxy too.** Bialet already returns 403 for
  `_`/`.`-prefixed paths, but the proxy can return 403 first: a second layer
  in case an app or a planted symlink ever serves such a file.

See [Deployment](deployment.md) for ready-to-paste nginx, Apache, and Caddy
configs with these settings.

> ⚠️ Pitfall: a proxy body cap that is *higher* than your app's needs
> re-opens the CPU-exhaustion and memory-exhaustion risks above. Keep it as
> low as your uploads actually require.

### Private Files

Files and directories whose name starts with `_` or `.` are forbidden from
direct HTTP access: the server returns 403. This is what protects
`_app.wren`, `_migration.wren`, `_db.sqlite3`, and your configuration from
being downloaded. Name anything private with a leading `_` or `.`.

`/_health` is reserved for the server itself and is answered only to a direct
loopback request whose `Host` is also a loopback name (`127.0.0.0/8` or
`localhost`); everyone else gets the normal 403. The `Host` check blocks a
DNS-rebinding page from reading the endpoint through a browser on the same
machine. A request carrying `X-Real-IP`, `Forwarded`, `Via`, or any
`X-Forwarded-*` header is treated as proxied and refused too, so a remote client
cannot reach it by claiming to be local and a same-host proxy cannot publish it
by accident. See [Health Endpoint](usage.md#health-endpoint).

The `-i`/`--ignore` list is a **serving** policy, not a Wren read boundary: it
does not apply to `Markdown.file()`, `Markdown.list()` or `Markdown.meta()`. A
root-level `README.md` or `AGENTS.md` is ignored over HTTP but can still be read
from Wren, so keep secrets in a `_`/`.`-prefixed file and prefer an allow-list
over a raw request value. See [Markdown](markdown.md).

The single exception is the RFC 8615 `.well-known` namespace: a URL whose
first segment is exactly `.well-known` is public, and everything below it is
served like any other file. That is required by ACME/Let's Encrypt, OAuth 2.0
and OpenID Connect, WebFinger, app links, and `security.txt`. The exemption is
case-sensitive, applies only as the first path segment (`/foo/.well-known/x`
is still 403), and does not survive path traversal
(`/.well-known/../.env` is still 403). See
[Advanced Routing](#the-well-known-exception). Never place
secrets under `.well-known`: it is world-readable by definition.

> ⚠️ Pitfall: `_db.sqlite3` contains your data and your session table.
> It is already blocked from HTTP access, but the app directory on disk is
> not a sandbox. Keep it out of version control backups you share, and
> restrict filesystem access to the user that runs the server.

### Database File Permissions

On Linux and macOS Bialet creates a new `_db.sqlite3` with mode `0600`, so
only the user running the server can read it; SQLite gives the `-wal` and
`-shm` files the same mode. A database that already exists keeps its mode: one
created by an older version under the common `umask 022` is a world-readable
`0644` file, and any local user on a shared host can read the whole database:
uploaded files, password hashes, and cached remote modules included.

A restrictive umask also covers every other file the server creates:

```bash
umask 0077
bialet -p 7001 /www/myapp
```

Under systemd, set `UMask=` on the service instead:

```ini
[Service]
UMask=0077
```

If the database already exists, tighten it with `chmod`. Redo this after
any migration or restore that recreates the file:

```bash
chmod 600 /www/myapp/_db.sqlite3
```

> ⚠️ Pitfall: a world-readable `_db.sqlite3` is as exposed as a leaked
> backup: no HTTP request is needed to read it. Restrict the app root to
> the user that runs the server and keep the file out of shared backups.

### Resource Limits

The server can enforce memory and CPU ceilings per app with CLI flags, which
limits the blast radius of a runaway script or a memory-exhaustion attack:

```bash
bialet -p 7001 -m 1024 -M 2048 -c 600 -C 900 /www/myapp
```

- `-m` / `-M`: soft / hard memory limit in MB, enforced on **Linux only**
  (`RLIMIT_AS` on the HTTP child). macOS and Windows builds run with no memory
  ceiling; put a container or service-manager limit around them instead.
- `-c` / `-C`, soft / hard CPU time limit in seconds: the soft one sends
  `SIGXCPU`, the hard one `SIGKILL`, and the supervisor restarts the HTTP child
  on either (which drops the bytecode cache). `0` disables the limit.
- `-b`: max request body in KB (default 128 KB)

Request bodies are rejected with `413 Payload Too Large` before parsing when
they exceed the smaller of the `-b` limit and a memory-safe ceiling (`-m` /
512, about 256 KB at the default 128 MB soft limit). This keeps worst-case body
parsing (one Wren string per line) inside the enforced `RLIMIT_AS` budget, so
a crafted body cannot crash the server child or stall it for minutes.

See the resource limits table in [Deployment](deployment.md) for defaults.

### Other Defaults

- SQLite `PRAGMA foreign_keys` is **on** by default, so orphaned rows
  cannot accumulate through a careless delete.
- File uploads are stored inside the SQLite database, not on disk: they
  are never served from a writable directory. See the `File` class in the
  [Reference](reference.md).
- Every response carries `X-Content-Type-Options: nosniff`. Responses rendered
  by Wren also carry `Cache-Control: no-store`, so a shared cache cannot replay
  one user's authenticated page to another. Call
  `Response.header("Cache-Control", "public, max-age=60")` on a page that is
  genuinely public and cacheable.
- `Response.file` only serves script-free media types inline; an uploaded
  `text/html` or `image/svg+xml` is downloaded as an attachment instead.
- A request with two `Content-Length` headers, or with any
  `Transfer-Encoding`, is refused with `400`: chunked bodies are not
  implemented, and two lengths can be framed differently by a proxy.
- A request target too long to resolve inside `PATH_SIZE` is refused with
  `414` instead of being truncated to a different route.
- Validate user input before trusting it: check types and ranges, convert
  with `Num.fromString()`, and reject values you did not expect. Do this in
  your domain classes before saving, and again in the form handler.

## Security Checklist

1. Interpolate untrusted values with `{{ }}` and rely on the automatic
   escaping; mark intentional markup with `HtmlNode` or `.raw`.
2. Never build SQL from strings: use `?` placeholders and pass values as
   parameters.
3. Use `.order()` with an allow-list for sortable columns.
4. Put `{{ session.csrf }}` in every state-changing form and check
   `session.csrfOk` on POST.
5. Guard `Request.post(...)` with `|| ""` before string operations.
6. Store passwords with `Util.hash` / `Util.verify`, never plaintext, and
   throttle login attempts so each one cannot burn ~100 ms of CPU freely.
7. Run behind a reverse proxy with TLS; bind Bialet to `127.0.0.1`.
8. Cap the request body and set a total read deadline at the proxy; buffer
   the full body before forwarding.
9. Keep private files (`_`-prefixed) out of shared backups and repositories.
10. Use `-m` / `-M` / `-c` / `-C` to cap memory and CPU.
11. Validate and convert input with `Num.fromString()` before numeric math.
