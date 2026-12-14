# Making HTTP Calls

Bialet can call other HTTP services from your `.wren` code. Use this to
integrate third-party APIs, pull remote data, or post webhooks. This page
covers the `Http` class end to end. For exposing your own API instead, see
[Building REST APIs](rest-api.md).

The `Http` class is a thin wrapper around libcurl (POSIX) or a raw sockets
client (Windows). It supports GET, POST, PUT, DELETE, and any other method,
custom headers, Basic and bearer-token auth, form or JSON bodies, per-call
timeouts, and a persistent cookie jar.

## Quick Start

```wren
// Simple GET - returns the response body
var ip = Http.get("https://api.ipify.org?format=json")
System.print(ip["ip"])

// Simple POST - data is sent as JSON
var created = Http.post("https://api.example.com/users", {"name": "Ada"})
System.print(created["id"])
```

The response of a successful (2xx) call is parsed as JSON when the server
responds with a JSON `Content-Type`, and returned as a plain string otherwise.
The exact rules are covered under [Response Handling](#response-handling).

## HTTP Methods

### GET

```wren
var users = Http.get("https://api.example.com/users")

// With options
var users = Http.get("https://api.example.com/users?active=1", {
  "headers": {"X-API-Key": "your-key"}
})
```

### POST

`Http.post` sends the body as JSON (`Content-Type: application/json`). Pass a
map, a list, or a pre-built JSON string. Use the `form` option for
`application/x-www-form-urlencoded` bodies instead (see
[Form-Encoded Bodies](#form-encoded-bodies)).

```wren
// Map is stringified automatically
Http.post("https://api.example.com/users", {"name": "Ada", "role": "admin"})

// Raw JSON string
Http.post("https://api.example.com/users", Json.stringify({"name": "Ada"}))

// Empty body is allowed
Http.post("https://api.example.com/hooks/trigger")
```

### PUT and DELETE

```wren
Http.put("https://api.example.com/users/1", {"name": "Grace"})

Http.delete("https://api.example.com/users/1")
```

### Other Methods (PATCH, HEAD, ...)

Use `Http.request(url, method, data, options)` for anything else:

```wren
var result = Http.request("https://api.example.com/users/1", "PATCH",
                          {"name": "Grace"}, {})
```

## Options

Every shortcut accepts an optional options map:

| Key               | Type       | Description                                              |
| ----------------- | ---------- | -------------------------------------------------------- |
| `headers`         | Map        | Header names to values, sent on the request              |
| `basicAuth`       | Map        | `username` / `password` for Basic auth                   |
| `token`           | String     | Sends `Authorization: Bearer <token>`                    |
| `form`            | Map        | Sends the body as `application/x-www-form-urlencoded`    |
| `timeout`         | Number     | Total transfer timeout in milliseconds (default 20000)   |
| `connectTimeout`  | Number     | Connect timeout in milliseconds (default 2000)           |
| `stripHeaders`    | List       | Extra header names dropped on a cross-origin redirect    |

```wren
var options = {
  "headers": {"User-Agent": "bialet-app", "Accept": "application/json"},
  "basicAuth": {"username": "admin", "password": "secret"},
  "timeout": 10000,
  "connectTimeout": 3000
}
var data = Http.get("https://api.example.com/protected", options)
```

`Content-Type` defaults to `application/json` when you don't set one in
`headers` and don't use the `form` option. Every other common header goes
through `headers` directly.

## Authentication

### Bearer Token

Use the `token` option to send a `Authorization: Bearer <token>` header:

```wren
var zones = Http.get("https://api.cloudflare.com/client/v4/zones",
                     {"token": Config.get("API_TOKEN")})
```

This is equivalent to setting the header manually. Use the manual form when
you need a non-Bearer scheme or extra headers:

```wren
var options = {
  "headers": {
    "Authorization": "Bearer %(Config.get("API_TOKEN"))",
    "Content-Type": "application/json"
  }
}
var zones = Http.get("https://api.cloudflare.com/client/v4/zones", options)
```

### HTTP Basic Auth

```wren
var options = {
  "basicAuth": {"username": "admin", "password": "secret"}
}
var data = Http.get("https://api.example.com/basic-protected", options)
```

Bialet base64-encodes the credentials and sends the `Authorization: Basic ...`
header for you. Do **not** add a `basicAuth` entry and an `Authorization`
header at the same time: the header wins and the credentials are sent twice.

### Custom Auth Headers

Any auth scheme that fits in a header works with plain `headers`, including
cookies (`Cookie`), session tokens, and signatures:

```wren
var options = {
  "headers": {
    "Cookie": "session=abc123",
    "X-Signature": Util.sha256("payload")
  }
}
```

(form-encoded-bodies)=

## Form-Encoded Bodies

Pass a map to the `form` option to send
`application/x-www-form-urlencoded` data. Values are URL-encoded
automatically:

```wren
var options = {
  "form": {"username": "ada", "remember": "on"}
}
var data = Http.post("https://api.example.com/login", {}, options)
```

The `form` option overrides both the default JSON body and any `Content-Type`
header you set. This is the option to reach for when talking to traditional
web forms.

## Query Strings

Use `Http.url(base, params)` to append URL-encoded query parameters to a URL.
It inserts `?` or `&` as needed:

```wren
var url = Http.url("https://api.example.com/search",
                   {"q": "hello world", "page": 2})
// https://api.example.com/search?q=hello+world&page=2
```

`Http.query(params)` returns just the encoded `key=value&...` string if you
need to build the URL yourself.

## Cookies

Response `Set-Cookie` headers are collected into a cookie jar. On later calls,
the stored cookies are sent back as a `Cookie` header, useful for maintaining
a server-side session across calls:

```wren
// First call receives a Set-Cookie and stores it in the jar
Http.get("https://api.example.com/login", {"form": {"user": "ada"}})

// Subsequent calls automatically send Cookie: <stored cookies>
var profile = Http.get("https://api.example.com/me")
```

The jar is scoped per host: every cookie is keyed on the host that set it, so a
cookie set by one host is never sent to a different host. `Path`, `Secure`, and
`Max-Age` are honored. The `Domain` attribute is **not** honored: see the
pitfalls. If you want to opt out of the jar entirely, set an explicit `Cookie`
header in `headers`; it takes precedence over the jar.

(response-handling)=

## Response Handling

### Shortcuts Return Convenience Values

The static shortcuts (`Http.get`, `Http.post`, ...) return:

- The parsed JSON value when the status is 2xx and `Content-Type` is JSON.
- The body string when the status is 2xx and `Content-Type` is not JSON.
- `null` for everything else: a non-2xx status, a transport failure (DNS,
  connection, timeout), or even an unexpected error while reading the
  response (e.g. a malformed JSON body). A shortcut call never raises a
  runtime error and never takes the page down.

Check `Http.error`, `Http.errorMessage`, and `Http.status` (all static
getters reflecting the outcome of the *last* shortcut call) to tell these
cases apart:

```wren
var result = Http.get("https://api.example.com/users")
if (result == null) {
  if (Http.error != 0) {
    // Transport failure - DNS, connection refused, timeout, ...
    System.log("HTTP transport error %(Http.error): %(Http.errorMessage)")
  } else {
    // A real response came back, just not 2xx
    System.log("HTTP request failed with status %(Http.status)")
  }
} else {
  // Success - JSON or string
}
```

> **Pitfall:** `Http.error`/`Http.errorMessage`/`Http.status` reflect the
> most recent shortcut call in the current request. Read them immediately
> after the call they describe, before making another `Http.get`/`post`/
> `put`/`delete` call that would overwrite them.

### Full Control with `Http.new()`

When you need the status code, response headers, or raw body, build an `Http`
instance and call `call(url, options)` directly:

```wren
var http = Http.new()
http.method = "GET"
if (http.call("https://api.example.com/users", {})) {
  var code = http.status
  var body = http.body
  var contentType = http.headers("content-type")
  System.print("Status: %(code), type: %(contentType)")
} else {
  System.print("Call failed with error code %(http.error)")
}
```

`Http.new()` exposes:

| Member           | Description                                            |
| ---------------- | ------------------------------------------------------ |
| `call(url, opts)`| Performs the request. Returns `true` on transport success |
| `method`         | Set before `call`: GET (default), POST, PUT, ...       |
| `postData`       | Set before `call` for the request body                 |
| `status`         | HTTP status code of the response                       |
| `body`           | Raw response body (string)                             |
| `headers(name)`  | A single response header value, lowercased key         |
| `headers`        | Map of all response headers, lowercased                |
| `error`          | Non-zero when the transport failed                     |
| `errorMessage`   | Human-readable transport error message (curl string)   |

> **Pitfall:** `call` returns `true` for any HTTP response, including 404 and
> 500. Check `http.status` yourself when you need to distinguish them.

> **Pitfall:** response headers and their values are lowercased before they are
> stored. `http.headers("Content-Type")` will **not** find the key; use
> `http.headers("content-type")`.

### Response Headers

Response headers live in the `headers` map, keyed by lowercased name:

```wren
var rateLimit = http.headers("x-ratelimit-remaining")
```

## Example: Cloudflare API Client

This is a compact real-world client for the Cloudflare v4 API. It shows the
core patterns: a bearer token in headers, JSON bodies, and GET/POST/DELETE
shortcuts. (Adapted from a live deployment.)

```wren
class Cloudflare {
  static options {{
    "headers": {
      "Authorization": "Bearer %( Config.get("CLOUDFLARE_API_TOKEN") )",
      "Content-Type": "application/json"
    }
  }}
  static url(path) { "https://api.cloudflare.com/client/v4/%(path)" }
  static urlZoneRecords { url("zones/%( Config.get("CLOUDFLARE_ZONE_ID") )/dns_records") }

  static listRecords(domain) {
    Http.get(urlZoneRecords + "?name=%(domain["fqdn"])", options)
  }
  static createRecord(domain) {
    var data = Json.stringify({
      "type": "CNAME",
      "name": domain["fqdn"],
      "content": domain["dns"],
      "ttl": 1,
      "proxied": true
    })
    Http.post(urlZoneRecords, data, options)
  }
  static deleteRecord(record) { Http.delete("%(urlZoneRecords)/%(record)", options) }
}
```

Configuration values are read with `Config.get` instead of being hardcoded.
Store secrets in the [Config store](configuration.md), never in the `.wren`
files themselves.

## Error Handling

`Http.error` is a numeric code, non-zero when the transport itself failed;
`Http.errorMessage` carries the underlying error text (from curl) for logging
and debugging. On a manually-built `Http.new()` instance these are read off
the instance; on the static shortcuts, `Http.error`/`Http.errorMessage`/
`Http.status` reflect the last shortcut call. The transport timeout defaults
to 20 seconds total with 2 seconds to connect: override per call with
`timeout` and `connectTimeout` (milliseconds), so a dead service returns an
error instead of hanging your app.

```wren
var http = Http.new()
http.method = "GET"
if (!http.call("https://api.example.com/health",
               {"timeout": 5000, "connectTimeout": 1000})) {
  // http.error is non-zero: DNS, connect, timeout, ...
  // http.errorMessage explains why, e.g. "Could not connect to server"
  return Response.json({"status": "down", "error": http.error,
                        "message": http.errorMessage})
}
```

## Pitfalls

- **The cookie jar does not support `Expires`.** `Max-Age`, `Path`, and
  `Secure` are honored, but a cookie that only carries an `Expires` date does
  not auto-expire in the jar.
- **The cookie jar ignores the `Domain` attribute.** Cookies are host-only: a
  `Domain` wide enough to cover subdomains cannot be validated without an
  embedded public-suffix list, and honoring one would let a host under a
  multi-label suffix (`co.uk`, `github.io`, ...) plant a cookie that the jar
  then sends to a different registrant. Store and send cookies for the exact
  host that set them instead.
- **`Request.post(name)` on the *other* side** returns `null` for missing keys:
  see [Building REST APIs](rest-api.md) when you build the receiving end.
- **Redirects are followed** automatically, up to 10 hops. A redirect that
  crosses an origin drops `Authorization`, `Cookie`, `Proxy-Authorization`, and
  basic auth. A custom auth header keeps following the hop unless you list it in
  the call's `stripHeaders` option, or set
  `Http.stripHeaders = ["X-Api-Key"]` at the top of the route file (or a module
  it imports) before its calls. The per-call list is added to that class-wide
  list; both are per-request state, not saved configuration.
- **Response size caps.** One call buffers at most 32 MiB of body and 64 KiB of
  response headers. A larger response is a transfer error, not a truncated
  body. This is what keeps one call from exhausting the worker's memory under
  the default `-m 128` limit.
- **An empty POST/PUT/PATCH still sends `Content-Length: 0`**, instead of a
  bodiless request that some servers answer with `411 Length Required`.
- **A body may contain NUL bytes.** The length is sent from the Wren string, not
  measured with `strlen`, so binary payloads are not truncated.
- **A response body is delivered byte for byte**, with no trimming of leading or
  trailing whitespace. An API that answers with a trailing newline includes it.
  Header values are lower-cased, as documented under
  [Response Handling](#response-handling).

(ssrf)=

## Security: outbound requests and SSRF

`Http` has no address allowlist. It will connect to whatever URL the code
passes, including loopback, link-local (the cloud metadata service at
`169.254.169.254`), a private RFC 1918 range, or a redirect to one of them.
The only restriction is the scheme: `http` and `https`, on the initial request
and on every redirect hop.

That is the right default for an app that calls its own sidecar or a
development server, and it is a full-read SSRF primitive for an app that passes
a user-supplied URL to `Http`:

- a webhook tester, feed reader, image proxy or link preview;
- an OIDC discovery or JWKS fetch whose issuer URL comes from the request;
- any endpoint that lets a client choose a "callback" or "return URL".

If user input can reach the URL, validate it in the app before the call:
allowlist the hosts you actually use, or parse the URL and refuse loopback,
link-local and private addresses. The check has to run after DNS resolution
(when you can) and again on every redirect hop, because a public hostname can
resolve to `127.0.0.1` or redirect there. `Http.safeUrl()` is not that check: it
only rejects control bytes, so the URL cannot inject a second request line.

```wren
var PUBLIC_HOSTS = ["api.example.com", "hooks.example.net"]

static allowed_(url) {
  var host = url[url.indexOf("://") + 3..-1].split("/")[0].split(":")[0].lower
  return PUBLIC_HOSTS.contains(host)
}
```

That example is a host allowlist, which is the only form that does not need a
DNS lookup in the request path. A blocklist of private ranges is weaker: it
misses DNS rebinding and every new cloud metadata address.

## Stubbing Calls in Tests

`bialet -T` runs in-process, so a call to a real API would leave the machine and
make the suite depend on a third party. Pin the response with `Test.stubHttp`:

```wren
// _tests/checkout.wren
Test.stubHttp("https://api.example.com/charge", {
  "status": 200,
  "headers": {"Content-Type": "application/json"},
  "body": "{\"ok\":true}"
})

Test.post("/checkout", {"amount": "1999"}).status(302)
Test.assert(Test.httpCalls.count == 1, "the handler called the API once")
```

The pattern is the full URL with `*` wildcards. The first match wins, and a URL
that matches no stub still goes to the real network with the real timeout.
`Test.httpCalls` lists the matched calls; `Test.clearHttpStubs()` removes the
stubs. See [Testing § Stubbing Outbound HTTP Calls](tests.md#stubbing-outbound-http-calls)
for the response keys and the full API.

## Missing Features

Not every HTTP client feature is implemented yet. Multipart/file uploads are
planned: see the
[Roadmap](https://github.com/bialet/bialet/blob/main/ROADMAP.md).
