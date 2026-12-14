//
// This file is part of Bialet, which is licensed under the
// MIT License.
//
// Copyright (c) 2023-2026 Rodrigo Arce
//
// SPDX-License-Identifier: MIT
//
// For full license text, see LICENSE.md.

class Request {
  static init(message, route, files, fields) {
    __message = message
    __headers = {}
    __get = {}
    __post = {}
    __files = files
    var lines = message.split("\n")
    var tmp = lines.removeAt(0).split(" ")
    __method = tmp[0].upper
    __fullUri = tmp[1]
    __body = ""
    // Split the query off before the path is segmented: /notes?page=2 is the
    // route /notes with a parameter, not a segment called "?page=2".
    var uriSeparator = __fullUri.indexOf("?")
    if (uriSeparator > 0) {
      __uri = __fullUri[0...uriSeparator]
      __get = parseQuery(__fullUri[uriSeparator+1...__fullUri.byteCount_])
    } else {
      __uri = __fullUri
    }
    // Collapse repeated leading slashes. A request target of "//admin/secret"
    // reached the same handler as "/admin/secret" while Request.uri kept the
    // extra slash, so an app guard written as startsWith("/admin") was bypassed.
    // The router still matches the raw path; only the app-visible URI is
    // canonical.
    while (__uri.startsWith("//")) {
      __uri = __uri[1...__uri.byteCount_]
    }
    // The matched route prefix comes from the raw path, so it needs the same
    // normalization; otherwise "//admin/x" kept a route of "//admin" and the
    // segment split disagreed with the same request spelled "/admin/x".
    while (route.startsWith("//")) {
      route = route[1...route.byteCount_]
    }
    var routeRest = (route.count > 0 && __uri.startsWith(route)) ? __uri[route.byteCount_..-1] : __uri
    __segments = routeRest.trimStart("/").split("/")
    var startBody = false
    var headerName
    var headerValue
    var bodyLines = []
    for (line in lines) {
      if (startBody) {
        bodyLines.add(line)
        continue
      }
      if (line.trim() == "") {
        startBody = true
        continue
      }
      tmp = line.split(":")
      // A line without ':' is not a header field; the C scanner never matches
      // it, so it must not overwrite an earlier value with "".
      if (tmp.count < 2) continue
      var rawName = tmp.removeAt(0)
      // RFC 7230 forbids whitespace before the colon. Skipping such a line
      // keeps the app-visible map in step with the C multipart detector, which
      // never matches a name followed by anything but ':'.
      if (rawName != rawName.trim()) continue
      headerName = rawName.trim().lower
      headerValue = tmp.join(":").trim()
      if (headerName == "cookie") {
        Cookie.parseHeader(headerValue)
      }
      __headers[headerName] = headerValue
    }
    // The message was split on "\n", so the body is joined back with it.
    // join("") dropped every LF: "a=1\r\nb=2" reached the app as "a=1\rb=2",
    // breaking signatures over the raw body and multi-line values.
    __body = bodyLines.join("\n")
    // A form body is not POST-only: PUT, PATCH and DELETE handlers use
    // Request.post too, and csrfOk reads the token from it. Parsing only POST
    // made csrfOk false on those methods while the docs told apps to call it.
    // Other methods parse only an actual form body, so a JSON PUT does not
    // produce a map full of JSON fragments.
    var contentType = "%(__headers["content-type"] || "")".lower
    var isForm = fields != "" || contentType.contains("application/x-www-form-urlencoded")
    if (__method == "POST" || isForm) {
      __post = fields != "" ? parseFields_(fields) : parseQuery(__body)
    }
  }

  // The text fields of a multipart body, extracted by the server as
  // percent-encoded "name=value" pairs (every pair has its "="). File parts are
  // not included: they are read with Request.file.
  static parseFields_(encoded) {
    var all = {}
    for (pair in encoded.split("&")) {
      var eq = pair.indexOf("=")
      if (eq < 0) continue
      all[Util.urlDecode(pair[0...eq])] = Util.urlDecode(pair[eq + 1...pair.byteCount_])
    }
    return all
  }

  static parseQuery(query) {
    var all = {}
    query = query.trim()
    if (query == "") {
      return all
    }
    // @TODO Support arrays in URL and POST query
    query.split("&").each{|q|
      var value = true
      // Split on the first '=' only: a value may contain more (base64 padding,
      // a nested "=" in a URL). q.split("=") truncated `?x=abc==` to "abc".
      var eq = q.indexOf("=")
      var key = Util.urlDecode(eq < 0 ? q : q[0...eq])
      if (eq >= 0) {
        value = Util.urlDecode(q[eq + 1...q.byteCount_])
      }
      all[key] = value
    }
    return all
  }

  // Getters
  static method { __method }
  static uri { __uri }
  static body { __body }
  static isPost { __method == "POST" }
  // Public URL pieces. Behind a proxy the app sees the proxy's authority and
  // plain HTTP, so the scheme comes from Util.isHttpsRequest (the first hop of
  // X-Forwarded-Proto or Forwarded) and the authority is the Host header.
  // X-Forwarded-Host is deliberately not consulted: any client can set it.
  static scheme { Util.isHttpsRequest ? "https" : "http" }
  static host { header("host", "localhost") }
  // The absolute base for links and emails. BIALET_BASE_URL wins when set,
  // because a proxied request can still carry the wrong Host and a cron job
  // carries none. Trailing slashes are stripped so absoluteUrl can add one.
  static baseUrl {
    var configured = Config.get("BIALET_BASE_URL")
    if (configured != null) {
      var value = "%(configured)".trim().trimEnd("/")
      if (value.count > 0) return value
    }
    return "%(scheme)://%(host)"
  }
  static absoluteUrl(path) {
    if (path == null) return baseUrl
    var value = "%(path)".trim()
    if (value.count == 0) return baseUrl
    if (value.startsWith("/")) return baseUrl + value
    return "%(baseUrl)/%(value)"
  }
  // The URL the client requested, path and query included.
  static fullUrl { baseUrl + __fullUri }
  static isJson { header("content-type") == "application/json" }
  static json() { Json.parse(__body) }
  static header(name, default) {
    var value = header(name)
    return value == null ? default : value
  }
  static header(name) {
    if (name == null) return null
    var key = "%(name)".trim().lower
    return __headers[key] ? __headers[key] : null
  }
  // The two-argument forms default only on null. An empty string, false and
  // true are values the request carried, so they come back unchanged: a form
  // submitted with an empty field must not turn into the fallback.
  static get(name, default) {
    var value = get(name)
    return value == null ? default : value
  }
  static get(name) { __get[name] ? __get[name]:null }
  static query(name, default) { get(name, default) }
  static query(name) { get(name) }
  static post(name, default) {
    var value = post(name)
    return value == null ? default : value
  }
  static post(name) { __post[name] ? __post[name]:null }
  static route(pos, default) {
    var value = route(pos)
    return value == null ? default : value
  }
  static route(pos) { __segments.count > pos && __segments[pos] != "" ? __segments[pos]:null}
  static file(name) {
    if (!__files || __files.trim() == "") return null
    for (fileId in __files.split(",")) {
      fileId = fileId.trim()
      if (fileId == "") continue
      if (!Util.isDigits(fileId)) Fiber.abort("Invalid uploaded file id")
      var file = `SELECT * FROM BIALET_FILES WHERE name = ? AND id = ?`.first([name, fileId])
      // Reading an upload does not keep it: the row stays isTemp = 1 and inside
      // the aggregate pool until the handler calls .save (or .destroy). The old
      // getter called .save, so simply inspecting a file - including to reject
      // it - moved it out of the ceiling and the purge forever.
      if (file) return File.new(file)
    }
    return null
  }
  static login(user, pass) {
    var authHeader = Request.header("authorization")
    if (!authHeader) return Response.login()
    var parts = authHeader.split(" ")
    if (parts.count != 2 || parts[0].lower != "basic") return Response.login()
    // A real Basic credential is a few dozen characters. Refuse an
    // attacker-chosen length before spending any decoding work on it; the
    // header block is the only other bound on this value.
    if (parts[1].count > 4096) return Response.login()
    var decoded = Util.decodeBase64(parts[1])
    if (!decoded) return Response.login()
    var separator = decoded.indexOf(":")
    if (separator < 0) return Response.login()
    var loginUser = decoded[0...separator]
    var loginPass = decoded[separator + 1..-1]
    if (!Util.secureEquals(loginUser, user) || !Util.secureEquals(loginPass, pass)) {
      return Response.login()
    }
    return false
  }
}

class Response {
  static init {
    __headers = {"Content-Type": "text/html; charset=UTF-8",
                 "X-Content-Type-Options": "nosniff",
                 "Cache-Control": "no-store"}
    __cookies = []
    __status = 200
    __out = ""
    __useErrorFallback = false
    __fileId = null
    Cookie.init
  }

  // Getters
  static out { __out.trim() }
  static status { __status }
  // Each cookie and header is its own "\r\n"-terminated line. Concatenating
  // __cookies.join("\r\n") directly with the first header glued the last
  // cookie's final attribute onto the header (e.g. "Path=/Content-Type: ..."),
  // corrupting cookie attributes such as Path. Keep this single-line: this
  // Wren fork mis-parses a getter body whose binary operator ends a line.
  static headers { __cookies.map{|c| c + "\r\n"}.join() + __headers.keys.map{|k| k + ": " + __headers[k] + "\r\n"}.join() }

  static out(out) { __out = __out + "\r\n" + out.toString }
  static status(status) { __status = status }
  static useErrorFallback() { __useErrorFallback }
  static addCookieHeader(value) { __cookies.add("Set-Cookie: %(Util.headerValue(value))") }
  static header(header, value) {
    // The server writes the message framing itself (Connection: close and a
    // Content-Length computed from the body). An app value for one of these
    // gave one response two framings, e.g. two different Content-Lengths or
    // Transfer-Encoding next to Content-Length, which clients and proxies
    // resolve differently.
    var lower = "%(header)".trim().lower
    if (lower == "content-length" || lower == "transfer-encoding" ||
        lower == "connection" || lower == "keep-alive" || lower == "upgrade" ||
        lower == "te" || lower == "trailer" || lower == "proxy-connection") {
      Fiber.abort("Response header %(header) is set by the server")
    }
    Util.setHeader_(__headers, header, Util.headerValue(value))
  }
  // Out of band: the id of the blob Response.file selected, or null. The id
  // used to live in the body as a leading 0x1A marker, which client-influenced
  // output could forge to read an arbitrary BIALET_FILES row.
  static fileId { __fileId }
  static file(id) {
    var type = `SELECT type FROM BIALET_FILES WHERE id = ?`.val([id])
    if (!type) return false
    var numeric = id is Num ? id : Num.fromString("%(id)")
    if (!numeric) return false
    __fileId = numeric
    __out = ""
    // The type came from the uploader's part header, so it is untrusted. Only
    // media types that cannot execute script in the app's origin are served
    // inline; everything else (text/html, image/svg+xml, ...) is downloaded as
    // an opaque blob. nosniff is on by default in Response.init.
    var safe = Response.inlineFileType_(type)
    header("Content-Type", safe)
    if (safe != type.trim().lower) {
      header("Content-Disposition", "attachment; filename=\"download\"")
    }
    return true
  }
  static inlineFileType_(type) {
    var t = type is String ? type.trim().lower : ""
    var inline = ["image/png", "image/jpeg", "image/gif", "image/webp",
                  "image/avif", "application/pdf", "text/plain"]
    return inline.contains(t) ? t : "application/octet-stream"
  }

  static json(data) {
    header("Content-Type", "application/json; charset=UTF-8")
    var body = Json.stringify(data)
    __out = __out + "\r\n" + body
    return body
  }

  static cors(origin, methods, headers) {
    header("Access-Control-Allow-Origin", origin)
    header("Access-Control-Allow-Methods", methods)
    header("Access-Control-Allow-Headers", headers)
    if (Request.method == "OPTIONS") {
      status(204)
      return true
    }
    return false
  }
  static cors(origin) { cors(origin, "GET, POST, PUT, DELETE, OPTIONS", "Content-Type, Authorization") }
  static cors() { cors("*") }

  static page(title, message) { pageHtml(title, Util.htmlEscape(message)) }
  // defaultPage_ is a C native that renders the same page chrome as the
  // server's C-side fallbacks (see BIALET_HEADER_PAGE/BIALET_FOOTER_PAGE in
  // bialet.h), so the default pages live in one place instead of two.
  static pageHtml(title, messageHtml) { defaultPage_(Util.htmlEscape(title), messageHtml) }
  static end(code, title, message) {
    status(code)
    var content = page(title, message)
    __out = __out + "\r\n" + content
    return content
  }
  static endHtml(code, title, messageHtml) {
    status(code)
    var content = pageHtml(title, messageHtml)
    __out = __out + "\r\n" + content
    return content
  }

  static redirect(url) {
    header("Location", url)
    var safeUrl = Util.htmlEscape(url)
    return endHtml(302, "➡️ Redirect to", '<a href="%(safeUrl)">%(safeUrl)</a>')
  }
  static forbidden() {
    __useErrorFallback = true
    end(403, "🚫 Forbidden", "Sorry, you don't have permission to access this page")
  }
  static notFound() {
    __useErrorFallback = true
    end(404, "⚠️ Not found", "Uh-oh! No route found.")
  }
  static internalError() {
    __useErrorFallback = true
    end(500, "🚨 Internal Server Error", "Oops! Something broke.")
  }
  static payloadTooLarge() {
    __useErrorFallback = true
    end(413, "📦 Payload Too Large", "The request body is too large.")
  }
  static tooManyRequests() {
    __useErrorFallback = true
    end(429, "⏳ Too Many Requests", "Please slow down and try again later.")
  }
  static login() {
    header("WWW-Authenticate", 'Basic realm="Login required"')
    return endHtml(401, "🔒 Needs login", '<a href="javascript:location.reload()">Sign in</a> to access this page')
  }
}

class Cookie {
  static init { __cookies = {} }
  // Opt-in: mark every cookie Secure even when the request did not say it
  // arrived over HTTPS. For a deployment behind a TLS-terminating proxy whose
  // X-Forwarded-Proto cannot be trusted for every request.
  static forceSecure { __forceSecure != null && __forceSecure }
  static forceSecure=(value) { __forceSecure = value == true }
  static parseHeader(headerValue) {
    __cookies = {}
    for (cookieStr in headerValue.split(";")) {
      // First '=' only: the value itself may contain '=' (`tok=YWJjZA==`).
      var eq = cookieStr.indexOf("=")
      if (eq > 0) {
        __cookies[cookieStr[0...eq].trim()] = cookieStr[eq + 1...cookieStr.byteCount_].trim()
      }
    }
  }
  static set(name, value, options) {
    var safeName = Util.cookieToken(name, "Cookie name")
    var safeValue = Util.cookieValue(value, "Cookie value")
    var cookieOptions = {
      "Path": "/",
      "HttpOnly": true,
      "SameSite": "Lax"
    }
    // Secure follows X-Forwarded-Proto, which is client-supplied unless the
    // proxy overwrites it. An app that terminates TLS in front can set
    // Cookie.forceSecure = true to stop depending on that header.
    if (Util.isHttpsRequest || Cookie.forceSecure) {
      cookieOptions["Secure"] = true
    }
    // Attribute names are case-insensitive, and the defaults already use the
    // conventional spelling. A caller passing {"samesite": "Strict"} used to
    // add a second, ignored attribute instead of overriding SameSite.
    var canonical = {
      "expires": "Expires", "path": "Path", "domain": "Domain",
      "samesite": "SameSite", "httponly": "HttpOnly", "secure": "Secure",
      "max-age": "Max-Age"
    }
    for (key in options.keys) {
      var name = canonical[key.lower]
      cookieOptions[name == null ? key : name] = options[key]
    }
    var serialized = []
    for (key in cookieOptions.keys) {
      var safeKey = Util.cookieToken(key, "Cookie option")
      var optionValue = cookieOptions[key]
      if (optionValue == null || optionValue == false) continue
      if (optionValue == true) {
        serialized.add(safeKey)
      } else {
        serialized.add("%(safeKey)=%(Util.cookieValue(optionValue, safeKey))")
      }
    }
    Response.addCookieHeader("%(safeName)=%(safeValue); %(serialized.join("; "))")
    __cookies[safeName] = safeValue
  }
  static set(name, value){ set(name, value, {}) }
  static delete(name){ set(name, "", {"expires": "Thu, 01 Jan 1970 00:00:00 GMT"}) }
  static get(name, default){ __cookies != null && __cookies[name] ? __cookies[name]: default }
  static get(name){ get(name, null) }
}

class Session {
  static name { __name ? __name : "BIALETSESSID" }
  static name=(n) { __name = n }
  // BIALET_SESSION is written by unauthenticated requests: a client that drops
  // its cookie (or presents a fresh valid id) adds a row per request. Bound the
  // table the way the temp-upload pool is bounded, and expire on the write path
  // instead of only from Db.migrate at startup.
  static maxSessions { __maxSessions ? __maxSessions : 32768 }
  static maxSessions=(n) { __maxSessions = n }
  // bialet_run() builds and frees a Wren VM for every request, so the old
  // amortization counter here restarted at 0 each time and could never reach
  // its threshold: for one-write-per-request traffic (what Session.csrf
  // produces) the sweep never ran at all. Draw per write instead - about one
  // write in 62, the same shape PHP uses for session GC - so the trigger does
  // not depend on the VM or request lifetime.
  static sweepDue_ { Util.randomString(1).bytes[0] == 97 }
  static sweep_() {
    // Cap each statement: a backlog built up while the trigger was broken must
    // not block the single worker in one pass. Later sweeps make progress.
    var batch = 1000
    // An id expires when it has been idle for 30 days: the age test has to be
    // on MAX(updatedAt) per id, not on individual rows. rotate() writes the
    // _bialet_authenticated marker once and nothing refreshes it, so testing
    // rows deleted an actively used session on day 31 by its marker row.
    `DELETE FROM BIALET_SESSION WHERE id IN (SELECT id FROM BIALET_SESSION GROUP BY id HAVING MAX(updatedAt) < datetime('now', '-30 days') LIMIT ?)`.query(batch)
    var row = `SELECT COUNT(*) AS c FROM (SELECT id FROM BIALET_SESSION GROUP BY id)`.first()
    if (!row) return
    var live = Num.fromString("%(row["c"])")
    if (!live) return
    var excess = live - Session.maxSessions
    if (excess > 0) {
      if (excess > batch) excess = batch
      // The cap may only evict sessions that were never authenticated. A
      // flood adds one fresh id per request, so the oldest rows are the
      // logged-in users' login-time rows, and deleting those logs them out
      // globally. rotate() marks the id it mints, so the candidates here are
      // the ids without that marker; a session that was authenticated stays
      // until the idle expiry above removes it. The inner NOT IN is guarded
      // against a NULL id: SQLite allows one in a composite text key, and a
      // single NULL would make NOT IN unknown for every row and silently
      // disable the cap.
      `DELETE FROM BIALET_SESSION WHERE id IN (SELECT id FROM BIALET_SESSION WHERE id NOT IN (SELECT id FROM BIALET_SESSION WHERE key = '_bialet_authenticated' AND id IS NOT NULL) GROUP BY id ORDER BY MAX(updatedAt) ASC LIMIT ?)`.query(excess)
    }
  }
  static destroy() {
    var id = Cookie.get(Session.name)
    Cookie.delete(Session.name)
    // Only the caller's own id. Cross-id expiry is sweep_()'s job and has to
    // use the per-id MAX(updatedAt) rule: this statement used to carry
    // "OR updatedAt < date('now','-1 month')", so any principal's logout
    // deleted every session's login-time rows (the user id and the
    // _bialet_authenticated marker), which ended other users' live sessions
    // and stripped the marker the cap exemption depends on.
    if (id == null) return
    `DELETE FROM BIALET_SESSION WHERE id = ?`.query([id])
  }
  // A session identifier must look like one: non-empty, at most 128 bytes, and
  // URL-safe. The server only ever mints 40 random characters, so anything else
  // is either malformed or a truncated/oversized cookie. An id that merely
  // looks well formed is still adopted only when issued_() finds a row for it.
  static validId_(id) {
    if (id == null) return false
    if (id.count == 0 || id.count > 128) return false
    for (char in id) {
      var b = char.bytes[0]
      var ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
               b == 95 || b == 45
      if (!ok) return false
    }
    return true
  }
  // Mint a fresh identifier and drop the old session's rows. Call this after a
  // successful login so a session identifier planted before authentication is
  // worthless afterwards; the framework has no login hook of its own.
  static rotate() {
    var old = Cookie.get(Session.name)
    if (Session.validId_(old)) {
      `DELETE FROM BIALET_SESSION WHERE id = ?`.query([old])
    }
    var id = Util.randomString(40)
    Cookie.set(Session.name, id)
    // Mark the minted id as authenticated, so sweep_() can tell a logged-in
    // session from the anonymous rows a flood creates. Written directly: the
    // row is also what marks the id as issued, and going through set() would
    // construct a Session first, which now mints a different id because the
    // new one has no rows yet.
    `REPLACE INTO BIALET_SESSION (id, key, val, updatedAt) VALUES (?, '_bialet_authenticated', '1', CURRENT_TIMESTAMP)`.query([id])
    return id
  }
  // An identifier counts only if this server issued it, which is what makes a
  // planted id worthless. validId_ only says "looks like an id"; a client that
  // sent `BIALETSESSID=AAAA` before logging in kept that id after login, because
  // nothing checked that it belonged to a session this server minted.
  static issued_(id) {
    return `SELECT 1 AS present FROM BIALET_SESSION WHERE id = ? LIMIT 1`.first([id]) != null
  }
  construct new() {
    _id = Cookie.get(Session.name)
    if (!Session.validId_(_id) || !Session.issued_(_id)) {
      _id = Util.randomString(40)
      Cookie.set(Session.name, _id)
      // Record the id so the next request recognizes it as issued. A session
      // with no rows at all is indistinguishable from an attacker's guess.
      `REPLACE INTO BIALET_SESSION (id, key, val, updatedAt) VALUES (?, '_bialet_issued', '1', CURRENT_TIMESTAMP)`.query([_id])
      // This insert runs on every cookie-less request, including read-only
      // pages and bots. The cap/expiry sweep lives on the write path, so it has
      // to run here too or the table grows without bound.
      if (Session.sweepDue_) Session.sweep_()
    }
    __values = {}
    var res = `SELECT key, val FROM BIALET_SESSION WHERE id = ? ORDER BY updatedAt DESC`.fetch([_id])
    if (res && res.count > 0) {
      res.each{|r| __values[r["key"]] = r["val"] }
    }
  }
  static id { Session.new().id }
  id {
    sync_()
    return _id
  }
  get(key) {
    sync_()
    return __values[key] ? __values[key] : null
  }
  // Reconcile this instance with the live cookie before a read. rotate() and
  // destroy() change the cookie underneath an instance that was built earlier
  // in the request, and the constructor snapshot used to keep serving the
  // retired id and its values until the next set(). A valid different id is
  // reloaded from the table; a cleared cookie (destroy) leaves this instance
  // naming no session, so reads return null instead of the stale snapshot.
  sync_() {
    var current = Cookie.get(Session.name)
    if (current == _id) return
    if (!Session.validId_(current)) {
      _id = null
      __values = {}
      return
    }
    _id = current
    __values = {}
    var res = `SELECT key, val FROM BIALET_SESSION WHERE id = ? ORDER BY updatedAt DESC`.fetch([_id])
    if (res && res.count > 0) {
      res.each{|r| __values[r["key"]] = r["val"] }
    }
  }
  set(key, value) {
    // rotate() earlier in this request retired the identifier this instance was
    // built with, and destroy() may have cleared the cookie: follow the live
    // cookie instead of the stale copy, or a planted pre-login identifier keeps
    // receiving authenticated state after rotate() deleted its row.
    var current = Cookie.get(Session.name)
    if (!Session.validId_(current)) {
      current = Util.randomString(40)
      Cookie.set(Session.name, current)
    }
    if (current != _id) {
      _id = current
      __values = {}
    }
    // The value is stored as text, and "%(value)" is the wrong tool for that:
    // interpolation drops Bool false and renders null as "", so
    // set("admin", user["admin"] == 1) stored "" for false and the next request
    // read that empty string back as truthy. Bind the value itself instead, so
    // null becomes SQL NULL (read back as null) and only strings ever reach the
    // table. A Bool is refused rather than guessed at: "" / "false" / "0" all
    // look falsy to different readers, so the caller picks "1" or "0" and the
    // one rule lives in the app.
    var stored = null
    if (value != null) {
      if (value is Bool) Fiber.abort("Session.set stores text; use \"1\"/\"0\" for a flag")
      stored = value.toString
    }
    __values[key] = stored
    `REPLACE INTO BIALET_SESSION (id, key, val, updatedAt) VALUES (?, ?, ?, CURRENT_TIMESTAMP)`.query(_id, key, stored)
    // Amortize the sweep: an unauthenticated flood can add one row per request,
    // and a count+evict on every write would itself be work for that flood.
    // The trigger cannot live in a class variable here - that state is per-VM
    // and this code runs in a fresh VM per request.
    if (Session.sweepDue_) {
      Session.sweep_()
    }
  }
  csrf {
    var token = get("_bialet_csrf")
    if (!token) {
      token = Util.randomString(60)
      set("_bialet_csrf", token)
    }
    return HtmlNode.new('<input type="hidden" name="_bialet_csrf" value="%( Util.htmlEscape(token) )">')
  }
  csrfOk { Util.secureEquals(get("_bialet_csrf"), Request.post("_bialet_csrf")) }
  // Statics so a handler or template can write Session.csrf / Session.csrfOk
  // without holding an instance. Each call builds a session from the live
  // cookie, so the token rendered by a GET is the one a later POST validates.
  static csrf { Session.new().csrf }
  static csrfOk { Session.new().csrfOk }
}

// Json library and Util functions are from Matthew Brandly
// https://github.com/brandly/wren-json
class Json {
  static parse(string) {
    return parse_(string)
  }

  static stringify(object) {
    return JsonStringifier.new(object).toString
  }

}

class JsonStringifier {
  construct new(object) {
    _object = object
  }

  toString { stringify(_object) }

  stringify(obj) {
    if (obj is Null) {
      return "null"
    }
    if (obj is Num || obj is Bool) {
      // JSON has no NaN or Infinity. Emitting the Wren spelling produced a
      // document no JSON parser accepts; null is the convention.
      if (obj is Num && (obj.isNan || obj.isInfinity)) return "null"
      return obj.toString
    } else if (obj is String) {
      var substrings = []
      // Escape special characters
      for (char in obj) {
        if (char == "\"") {
          substrings.add("\\\"")
        } else if (char == "\\") {
          substrings.add("\\\\")
        } else if (char == "\b") {
          substrings.add("\\b")
        } else if (char == "\f") {
          substrings.add("\\f")
        } else if (char == "\n") {
          substrings.add("\\n")
        } else if (char == "\r") {
          substrings.add("\\r")
        } else if (char == "\t") {
          substrings.add("\\t")
        } else if (char.bytes[0] <= 0x1f) {
          // Control characters!
          var byte = char.bytes[0]
          var hex = Util.lpad(Util.toHex(byte), 4, "0")
          substrings.add("\\u" + hex)
        } else {
          substrings.add(char)
        }
      }
      return "\"" + substrings.join("") + "\""

    } else if (obj is List) {
      var substrings = obj.map { |o| stringify(o) }
      return "[" + substrings.join(",") + "]"

    } else if (obj is Map) {
      // Keys are always strings in JSON. A Num key used to be emitted bare
      // ({1:"a"}), which is not JSON.
      var substrings = obj.keys.map { |key|
        return stringify("%(key)") + ":" + stringify(obj[key])
      }
      return "{" + substrings.join(",") + "}"
    }
  }
}

var HEX_CHARS = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F"]
var BASE64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

class Util {

  static randomString(length) { randomString_(toNum(length)) }
  // A null password used to interpolate to the four characters "null" and get
  // hashed: an empty form field silently became a credential, and
  // Util.verify(null, Util.hash(null)) returned true. Fail at the source
  // instead of storing a hash for something no user can type.
  static hash(password) {
    if (password == null) Fiber.abort("Util.hash: password cannot be null")
    return hash_("%( password )")
  }
  // Null means "no password supplied" (Request.post returns null for a missing
  // field), which is a failed login, not a crash: returning false here keeps
  // `if (Util.verify(Request.post("password"), row["password"]))` a 401.
  static verify(password, hash) {
    if (password == null || hash == null) return false
    return verify_("%( password )", "%( hash )")
  }

  // AES-256-GCM. The result is a self-describing envelope you can store as
  // text; decrypt returns null when the value was modified or the secret is
  // wrong.
  //
  // [secret] is either a passphrase (stretched with PBKDF2 and a fresh random
  // salt) or exactly 64 hex characters, which are used as a raw 256-bit key.
  static encrypt(value, secret) {
    if (value == null) Fiber.abort("Util.encrypt: value cannot be null")
    var s = (secret == null) ? "" : "%(secret)"
    if (s == "") Fiber.abort("Util.encrypt: secret cannot be empty")
    return encrypt_("%(value)", s)
  }

  // Returns null for a wrong secret, a tampered value, or a value that is not
  // an envelope at all -- the three are deliberately indistinguishable.
  static decrypt(value, secret) {
    if (value == null || secret == null) return null
    var s = "%(secret)"
    if (s == "") return null
    return decrypt_("%(value)", s)
  }

  static toNum(val) {
    if (!val) return 0
    if (val is Num) return val
    val = Num.fromString("%(val)")
    if (!val) return 0
    return val
  }

  static htmlEscape(value) {
    var input = value == null ? "" : "%(value)"
    var escaped = []
    for (char in input) {
      if (char == "&") {
        escaped.add("&amp;")
      } else if (char == "<") {
        escaped.add("&lt;")
      } else if (char == ">") {
        escaped.add("&gt;")
      } else if (char == "\"") {
        escaped.add("&quot;")
      } else if (char == "'") {
        escaped.add("&#x27;")
      } else {
        escaped.add(char)
      }
    }
    return escaped.join("")
  }

  static isDigits(value) {
    if (!value || value.count == 0) return false
    for (char in value) {
      var byte = char.bytes[0]
      if (byte < "0".bytes[0] || byte > "9".bytes[0]) return false
    }
    return true
  }

  // Constant-time byte comparison. String.count walks code points while
  // String[i] indexes bytes, so the old loop stopped before the end of a
  // multi-byte value and compared only each character's lead byte: "é"/"à",
  // "aéX"/"aéY" and "contraseña"/"contraseñX" were all reported equal. The
  // native side compares raw bytes and folds the length into the result.
  static secureEquals(left, right) {
    if (left == null || right == null) return false
    return secureEquals_("%(left)", "%(right)")
  }

  // Byte-wise: String iteration builds a one-character string per code point,
  // and these scans run on every header name/value of every HTTP call. The
  // decision is identical -- a multi-byte sequence's bytes are all >= 128.
  static hasHeaderBreak(value) {
    value = value == null ? "" : "%(value)"
    for (i in 0...value.byteCount_) {
      var byte = value.byteAt_(i)
      if (byte < 32 || byte == 127) return true
    }
    return false
  }

  static stripControlChars(value) {
    value = value == null ? "" : "%(value)"
    // The header path calls this on every value of every request, and the
    // common case has nothing to strip. Building a one-element list per
    // character and joining it allocated ~1 object per byte; scan first and
    // return the value untouched when it is already clean. Indexing bytes
    // instead of iterating code points keeps the scan to primitives.
    var clean = true
    for (i in 0...value.byteCount_) {
      var byte = value.byteAt_(i)
      if (byte < 32 || byte == 127) {
        clean = false
        break
      }
    }
    if (clean) return value
    // Rebuild from the same unit the scan used. String.[i] indexes a byte
    // offset and decodes the code point there; the decoder accepts overlong
    // forms, so value[i] turned C0 80 into a real NUL (and C0 8D/C0 8A into
    // CR/LF) and corrupted any multi-byte character next to a control byte.
    var sanitized = []
    for (i in 0...value.byteCount_) {
      var byte = value.byteAt_(i)
      if (byte >= 32 && byte != 127) {
        sanitized.add(String.fromByte(byte))
      }
    }
    return sanitized.join("")
  }

  static headerName(value) {
    value = value == null ? "" : "%(value)"
    var header = value.trim()
    if (header == "" || hasHeaderBreak(header) || header.contains(":") || header.contains(" ")) {
      Fiber.abort("Invalid response header name")
    }
    return header
  }

  // Header field names are case-insensitive (RFC 7230). The framework keeps
  // them in a Wren Map, which is not, so setting "content-type" next to the
  // default "Content-Type" used to emit two lines and let the transport pick
  // one. These helpers find the existing spelling and replace it.
  static headerKey_(map, name) {
    var lower = "%(name)".trim().lower
    for (key in map.keys) {
      // Keys are header names, always Strings (set through setHeader_).
      // Interpolating each key allocated a copy per comparison.
      if (key is String && key.lower == lower) return key
    }
    return null
  }

  static getHeader_(map, name) {
    var key = Util.headerKey_(map, name)
    return key == null ? null : map[key]
  }

  static setHeader_(map, name, value) {
    var key = Util.headerKey_(map, name)
    if (key != null) map.remove(key)
    map[Util.headerName(name)] = value
  }

  static headerValue(value) {
    return stripControlChars(value).trim()
  }

  static cookieToken(value, label) {
    value = value == null ? "" : "%(value)"
    var token = value.trim()
    if (token == "" || hasHeaderBreak(token)) Fiber.abort("%(label) is invalid")
    for (char in token) {
      if (char == " " || char == "\t" || char == ";" || char == "=" || char == ",") {
        Fiber.abort("%(label) contains invalid characters")
      }
    }
    return token
  }

  static cookieValue(value, label) {
    value = stripControlChars(value)
    if (value.contains(";")) {
      Fiber.abort("%(label) contains invalid characters")
    }
    return value
  }

  // Only the first hop counts: the proxy nearest the client is the one that
  // saw the transport. Forwarded used to be a substring test, so
  // "proto=httpsx" or a proto in a later element also counted as HTTPS.
  static isHttpsRequest {
    var forwardedProto = Request.header("x-forwarded-proto")
    if (forwardedProto && forwardedProto.split(",")[0].trim().lower == "https") return true
    var forwarded = Request.header("forwarded")
    if (!forwarded) return false
    for (pair in forwarded.split(",")[0].split(";")) {
      var eq = pair.indexOf("=")
      if (eq > 0 && pair[0...eq].trim().lower == "proto") {
        var value = pair[eq + 1..-1].trim().trim("\"").lower
        return value == "https"
      }
    }
    return false
  }

  static hexToDec(hexStr) {
    var decimal = 0
    var length = hexStr.count
    var base = 1 // Initialize base value to 1, i.e., 16^0
    for (i in (length - 1)..0) {
      var char = hexStr[i].bytes[0]
      var value = 0
      if (char >= "0".bytes[0] && char <= "9".bytes[0]) {
        value = char - "0".bytes[0]
      } else if (char >= "A".bytes[0] && char <= "F".bytes[0]) {
        value = char - "A".bytes[0] + 10
      } else if (char >= "a".bytes[0] && char <= "f".bytes[0]) {
        value = char - "a".bytes[0] + 10
      }
      decimal = decimal + value * base
      base = base * 16
    }
    return decimal
  }

  static toHex(byte) {
    var hex = ""
    while (byte > 0) {
      var c = byte % 16
      hex = HEX_CHARS[c] + hex
      byte = byte >> 4
    }
    return hex
  }

  static urlDecode(str) { urlDecode_("%(str)") }
  static monotonicMs { monotonicMs_() }

  static urlEncode(str) {
    var parts = []
    str = "%(str)"
    for (char in str) {
      if (char == " ") {
        parts.add("+")
      } else if (char == "\%") {
        parts.add("\%25")
      } else if (char == "&") {
        parts.add("\%26")
      } else if (char == "=") {
        parts.add("\%3D")
      } else if (char == "?") {
        parts.add("\%3F")
      } else {
        parts.add(char)
      }
    }
    return parts.join("")
  }

  static params(params) {
    var result = ""
    var first = true
    for (entry in params) {
      if (!first) {
        result = result + "&"
      }
      result = result + urlEncode(entry.key) + "=" + urlEncode(entry.value)
      first = false
    }
    return result
  }

  static lpad(s, count, with) {
    while (s.count < count) {
      s = "%(with)%(s)"
    }
    return s
  }

  // Both used to be quadratic: reverse prepended one character at a time
  // (copying the whole result each step), and getPositionForIndex re-counted
  // the whole reversed string on every loop iteration. One pass each now.
  static reverse(str) {
    var chars = str.toList
    var result = []
    var i = chars.count - 1
    while (i >= 0) {
      result.add(chars[i])
      i = i - 1
    }
    return result.join("")
  }

  static getPositionForIndex(text, index) {
    var lines = 0
    var sinceBreak = 0
    for (char in text.slice(0, index)) {
      if (char == "\n") {
        lines = lines + 1
        sinceBreak = 0
      } else {
        sinceBreak = sinceBreak + 1
      }
    }

    return {
      "line": lines,
      "column": lines > 0 ? sinceBreak + 1 : sinceBreak
    }
  }

  static sha256(input) { sha256_("%( input )") }

  // BASE64URL(SHA256(input)) without padding: PKCE's code_challenge for S256.
  static sha256Base64Url(input) { sha256Base64Url_("%( input )") }

  // RFC 4648 §5: URL-safe alphabet, no padding.
  static base64UrlEncode(input) { base64UrlEncode_("%( input )") }

  // Standard alphabet with '=' padding; round-trips with decodeBase64.
  static encodeBase64(input) { encodeBase64_("%( input )") }

  // Decodes standard Base64 (RFC 4648 §4). Returns null when the value is not
  // valid Base64: the old loop read four characters per group without checking
  // the length, so a truncated value (a garbled Authorization header) indexed
  // past the end and aborted the request with a 500 instead of letting the
  // caller answer 401. The final group may omit its '=' padding.
  static decodeBase64(input) {
    var count = input.count
    // One leftover character cannot encode a byte.
    if (count % 4 == 1) return null

    // Collect into a list and join once: appending with `+` per decoded byte
    // copied the whole accumulated prefix, so one long value cost Theta(n^2)
    // and could stall the single HTTP worker before any credential check.
    var out = []
    var i = 0

    while (i < count) {
      var b1 = BASE64_CHARS.indexOf(input[i])
      var b2 = (i + 1 < count) ? BASE64_CHARS.indexOf(input[i + 1]) : -1
      var c3 = (i + 2 < count) ? input[i + 2] : "="
      var c4 = (i + 3 < count) ? input[i + 3] : "="
      var b3 = c3 == "=" ? -1 : BASE64_CHARS.indexOf(c3)
      var b4 = c4 == "=" ? -1 : BASE64_CHARS.indexOf(c4)
      var last = i + 4 >= count
      i = i + 4

      if (b1 < 0 || b2 < 0) return null
      out.add(String.fromByte((b1 << 2) | (b2 >> 4)))

      // Padding may only appear in the final group, as "xx==" or "xxx=".
      if (b3 < 0) {
        if (b4 != -1 || !last) return null
      } else {
        out.add(String.fromByte(((b2 & 0xF) << 4) | (b3 >> 2)))
        if (b4 < 0) {
          if (!last) return null
        } else {
          out.add(String.fromByte(((b3 & 0x3) << 6) | b4))
        }
      }
    }

    return out.join("")
  }
}

class Config {
  static get(key) { `SELECT val FROM BIALET_CONFIG WHERE key = ?`.first([key])["val"] }
  static set(key, value) { `REPLACE INTO BIALET_CONFIG (key, val) VALUES (?, ?)`.query(key, value) }
  // Allow-list, as documented: true only for "1"/"true" (case-insensitive),
  // false for everything else including a missing key. The old denylist
  // (`!= "0"`) made "false", "off", "" and an absent row all true, so a
  // config-gated security decision failed open.
  static bool(key) {
    var v = get(key)
    if (v == null) return false
    var s = "%(v)".trim().lower
    return s == "1" || s == "true"
  }
  static num(key) { Num.fromString(get(key)) }
  static delete(key) { `DELETE FROM BIALET_CONFIG WHERE key = ?`.first(key) }
  static json(key) { Json.parse(get(key)) }
  static json(key, val) { set(key, Json.stringify(val)) }
  static enable(key) { set(key, "1") }
  static disable(key) { set(key, "0") }

  // Encrypted rows. The ciphertext is bound to [key]: copying it to another
  // config name makes it fail to decrypt instead of silently taking effect
  // somewhere else.
  //
  // Without a secret argument these use the deployment key loaded with
  // --secret-key-file. The key never reaches Wren, so it cannot be printed,
  // rendered, or read back with Config.get.
  static encrypt(key, value) { set(key, configEncrypt_(key, "%(value)")) }
  static encrypt(key, value, secret) { set(key, configEncrypt_(key, "%(value)", "%(secret)")) }

  // Returns null when the row is absent, or when the ciphertext does not
  // authenticate (wrong key, edited value, or a value that was never
  // encrypted).
  static decrypt(key) {
    var stored = get(key)
    if (stored == null) return null
    return configDecrypt_(key, "%(stored)")
  }
  static decrypt(key, secret) {
    var stored = get(key)
    if (stored == null) return null
    return configDecrypt_(key, "%(stored)", "%(secret)")
  }
}

// The deployment key lives outside the database, in the file named by
// --secret-key-file, and is only readable here as a yes/no. Exposing the key
// itself to Wren would put it one "%(...)" away from a log line or a response.
class Secret {
  static available { available_() }
}

class File {
  construct new(data) { set_(data) }
  construct get(id) { set_(`SELECT * FROM BIALET_FILES WHERE id = ? AND isTemp = 0`.first([id])) }
  construct create(name, type, file, size) { create_(name, type, file, size) }
  construct create(name, type, file) { create_(name, type, file, file.count) }
  create_(name, type, file, size) {
    var id = `INSERT INTO BIALET_FILES (name, originalFileName, type, file, size, isTemp) VALUES (?, ?, ?, ?, ?, 0)`.query([name, name, type, file, size])
    _name = name
    _id = id
    _type = type
    _size = size
    _file = file
    _isTemp = false
    _createdAt = null
  }
  set_(f) {
    if (!f) {
      _name = null
      _id = null
      _type = null
      _size = null
      _file = null
      _isTemp = false
      _createdAt = null
      return
    }
    _name = f["originalFileName"]
    _id = f["id"]
    _type = f["type"]
    _size = Num.fromString("%(f["size"])")
    _createdAt = f["createdAt"]
    // isTemp is 1 for a temporary row; the old comparison reported the
    // opposite of the row it described.
    _isTemp = f["isTemp"] == "1"
  }
  id { _id }
  type { _type }
  name { _name }
  size { _size }
  isTemp { _isTemp }
  createdAt { _createdAt }
  destroy() { `DELETE FROM BIALET_FILES WHERE id = ?`.query(_id) }
  save() {
    _isTemp = false
    `UPDATE BIALET_FILES SET isTemp = 0 WHERE id = ?`.query(_id)
    return this
  }
  temp() {
    _isTemp = true
    `UPDATE BIALET_FILES SET isTemp = 1 WHERE id = ?`.query(_id)
    return this
  }
}

class Db {
  static init {
    `CREATE TABLE IF NOT EXISTS BIALET_MIGRATIONS (version TEXT, hash TEXT, createdAt DATETIME DEFAULT CURRENT_TIMESTAMP)`.query()
    // A database created by an older binary has no hash column. Add it in place
    // instead of rebuilding the table, so the recorded history survives.
    if (`SELECT COUNT(*) FROM pragma_table_info('BIALET_MIGRATIONS') WHERE name = 'hash'`.toNum == 0) {
      `ALTER TABLE BIALET_MIGRATIONS ADD COLUMN hash TEXT`.query()
    }
    // Older binaries had no unique key on version, and two workers starting at
    // once could each record the same migration. Keep the first row and make
    // the column unique so a later race cannot insert the version twice.
    `DELETE FROM BIALET_MIGRATIONS WHERE rowid NOT IN (SELECT MIN(rowid) FROM BIALET_MIGRATIONS GROUP BY version)`.query()
    `CREATE UNIQUE INDEX IF NOT EXISTS BIALET_MIGRATIONS_VERSION ON BIALET_MIGRATIONS (version)`.query()
    `CREATE TABLE IF NOT EXISTS BIALET_SESSION (id TEXT, key TEXT, val TEXT, updatedAt DATETIME, PRIMARY KEY (id, key))`.query()
    // Older versions created BIALET_SESSION without a primary key, so REPLACE
    // inserted duplicate rows and reads were nondeterministic. Rebuild the table
    // in place when that schema is detected.
    if (`SELECT COUNT(*) FROM pragma_table_info('BIALET_SESSION') WHERE pk > 0`.toNum == 0) {
      `ALTER TABLE BIALET_SESSION RENAME TO BIALET_SESSION_OLD`.query()
      `CREATE TABLE BIALET_SESSION (id TEXT, key TEXT, val TEXT, updatedAt DATETIME, PRIMARY KEY (id, key))`.query()
      `INSERT OR IGNORE INTO BIALET_SESSION (id, key, val, updatedAt) SELECT id, key, val, updatedAt FROM BIALET_SESSION_OLD ORDER BY updatedAt DESC`.query()
      `DROP TABLE BIALET_SESSION_OLD`.query()
    }
    `CREATE TABLE IF NOT EXISTS BIALET_CONFIG (key TEXT PRIMARY KEY, val TEXT)`.query()
    `CREATE TABLE IF NOT EXISTS BIALET_LOGS (message TEXT, createdAt DATETIME DEFAULT CURRENT_TIMESTAMP)`.query()
    `CREATE TABLE IF NOT EXISTS BIALET_FILES (id INTEGER PRIMARY KEY, name TEXT, originalFileName TEXT, type TEXT, size INTEGER, file BLOB, isTemp INTEGER DEFAULT 1, createdAt DATETIME DEFAULT CURRENT_TIMESTAMP)`.query()
    // Created ad hoc from C before the first upload; declaring it here too makes
    // the framework schema complete in one place (and keeps it after a fresh
    // database).
    `CREATE TABLE IF NOT EXISTS BIALET_UPLOAD_LEASES (fileId INTEGER PRIMARY KEY, owner INTEGER, expiresAt INTEGER)`.query()
    // The upload path reads SUM(size) and COUNT(*) WHERE isTemp = 1 before the
    // handler runs, so without an index every multipart request scans every
    // file row, including the app's own saved files. The trailing columns let
    // evict_oldest_temp_upload's "ORDER BY createdAt ASC, id ASC LIMIT 1" read
    // the oldest row directly instead of sorting the whole temp pool per
    // deleted row. The older isTemp-only index is dropped: it is a prefix of
    // this one and only added write cost.
    `DROP INDEX IF EXISTS BIALET_FILES_ISTEMP`.query()
    `CREATE INDEX IF NOT EXISTS BIALET_FILES_TEMP_AGE ON BIALET_FILES (isTemp, createdAt, id)`.query()
    // Session.set's write-path sweep filters on updatedAt; without this index
    // both the sweep and Session.destroy scan every row.
    `CREATE INDEX IF NOT EXISTS BIALET_SESSION_UPDATED ON BIALET_SESSION (updatedAt)`.query()
    `CREATE TABLE IF NOT EXISTS BIALET_REMOTE_MODULES (module TEXT PRIMARY KEY, content TEXT, createdAt DATETIME DEFAULT CURRENT_TIMESTAMP)`.query()
    // Run again the initiliziation once we know the table exists.
    // BIALET_TIMEZONE is read once at startup by the runtime (see
    // date_set_default_zone), so Date uses it in every VM: migrations, cron and
    // each request. An app can still call Date.init(zone) to override it for
    // the current VM.
  }

  static clean {
    // TODO: Set expiration session and files date in config
    // Expire a whole id, judged by its most recent row. Deleting individual
    // rows older than a year removed the login-time user_id and marker from a
    // session that is used every day, which logged the user out on the next
    // boot. Session.sweep_ uses the same per-id MAX(updatedAt) rule.
    `DELETE FROM BIALET_SESSION WHERE id IN (SELECT id FROM BIALET_SESSION GROUP BY id HAVING MAX(updatedAt) < datetime('now', '-1 year'))`.query()
    `DELETE FROM BIALET_FILES WHERE isTemp = 1 AND createdAt < date('now', '-1 day')`.query()
    // Same retention the C log writer applies every 1000 lines.
    `DELETE FROM BIALET_LOGS WHERE createdAt < datetime('now', '-30 days')`.query()
  }

  static migrate(version, schemaOrCallback) { migrate(version, schemaOrCallback, true) }

  // [transaction] is the documented escape hatch: false runs the statements and
  // the history insert without the wrapping transaction, for migrations that
  // cannot run inside one (VACUUM, PRAGMA journal_mode, the
  // "PRAGMA foreign_keys = OFF" table rebuild). A failure then leaves the
  // earlier statements applied and no version row.
  static migrate(version, schemaOrCallback, transaction) {
    if (!(transaction is Bool)) {
      Fiber.abort("Db.migrate: the third argument must be a Bool (true to run the migration inside a transaction)")
    }
    // Date is initialized by the runtime at startup (BIALET_TIMEZONE) and
    // Date.tz always falls back to a string, so a callback may call Date.new()
    // and do date arithmetic even before anything touches the database.
    Db.init
    var currentHash = Db.migrationHash_(schemaOrCallback)
    // Cheap pre-check before taking the write lock: the common case is a
    // migration that already ran, and the re-check below is what settles a
    // concurrent apply.
    var applied = `SELECT version, hash FROM BIALET_MIGRATIONS WHERE version = ?`.first([version])
    if (applied) {
      Db.checkApplied_(version, applied["hash"], currentHash)
      Db.clean
      return
    }
    var statements = Db.migrationStatements_(schemaOrCallback)
    var savepoint = false
    if (transaction) {
      if (Db.inTransaction_()) {
        // A nested Db.migrate, or the per-test-file savepoint under `bialet -T`:
        // a BEGIN here fails with "cannot start a transaction within a
        // transaction", so nest a savepoint in the open unit instead.
        `SAVEPOINT bialet_migrate`.query()
        savepoint = true
      } else {
        // Take the write lock up front so two workers serialize here, and the
        // second one sees the row the first committed.
        `BEGIN IMMEDIATE`.query()
      }
      // Another process may have applied this version while we waited for the
      // lock. Re-check inside the unit, before running anything.
      if (`SELECT version FROM BIALET_MIGRATIONS WHERE version = ?`.first([version])) {
        if (savepoint) {
          `RELEASE bialet_migrate`.query()
        } else {
          `COMMIT`.query()
        }
        Db.clean
        return
      }
    }
    if (schemaOrCallback is Fn) {
      // No SQL text to hash: editing a callback is not detected.
      schemaOrCallback.call()
    } else if (schemaOrCallback is List) {
      // Documented form: a list of queries (backtick templates or SQL
      // strings) applied in order, each item one statement.
      for (q in statements) {
        if (q is String) {
          Query.fromString(q, [])
        } else {
          q.query
        }
      }
    } else {
      for (statement in statements) {
        Query.fromString(statement, [])
      }
    }
    `INSERT INTO BIALET_MIGRATIONS (version, hash) VALUES (?, ?)`.query([version, currentHash])
    if (transaction) {
      if (savepoint) {
        `RELEASE bialet_migrate`.query()
      } else {
        `COMMIT`.query()
      }
    }
    System.print("Migration applied - %(version)")
    Db.clean
  }

  // The hash covers the migration SQL exactly as written, comments and
  // whitespace included, so editing an already-applied migration is detected.
  // A Fn callback has no stored SQL text, so it cannot be hashed.
  static migrationHash_(schemaOrCallback) {
    if (schemaOrCallback is Fn) return null
    if (schemaOrCallback is List) {
      var parts = []
      for (q in schemaOrCallback) parts.add("%(q)")
      return Util.sha256(parts.join("\n;\n"))
    }
    return Util.sha256("%(schemaOrCallback)")
  }

  // The statements a migration runs. A List keeps its items (each one is a
  // single statement); a String or backtick Query is split on the semicolons
  // that really end a statement.
  static migrationStatements_(schemaOrCallback) {
    if (schemaOrCallback is Fn || schemaOrCallback is List) return schemaOrCallback
    return Query.split_("%(schemaOrCallback)")
  }

  // A row recorded by an older binary has no hash. Backfill it silently. Warn
  // only when both hashes exist and differ: the SQL being booted no longer
  // matches what ran, and the new SQL will not run.
  static checkApplied_(version, storedHash, currentHash) {
    if (currentHash == null) return
    var hash = storedHash == null ? "" : "%(storedHash)"
    if (hash == "") {
      `UPDATE BIALET_MIGRATIONS SET hash = ? WHERE version = ? AND (hash IS NULL OR hash = '')`.query([currentHash, version])
    } else if (hash != currentHash) {
      System.log("Warning: migration '%(version)' changed after it was applied; the new SQL will not run.")
    }
  }
  static save(table, values) { Query.new(table).save(values) }
  static delete(table, id) {
    // Same contract as save(): the table is interpolated into SQL, so it must
    // be a plain identifier and it must not name a framework table.
    var name = Query.identifier_(table, "table name")
    if (name.upper.startsWith("BIALET_")) return false
    return Query.fromString("DELETE FROM `%(name)` WHERE id = ?", [id])
  }
}

class Http {
  construct new() {
    _method = false
    _status = 0
    _headers = {}
    _body = ""
    _error = 0
    _errorMessage = ""
    _fullHeaders = ""
    _postData = ""
  }
  body { _body }
  status { _status }
  headers { _headers }
  headers(name) {
    if (name == null) return null
    var key = "%(name)".trim().lower
    return _headers.containsKey(key) ? _headers[key] : null
  }
  error { _error }
  errorMessage { _errorMessage }
  method { _method }
  method=(m) { _method = m }
  postData=(data) {
    if (!_method) {
      _method = "POST"
    }
    // Json.stringify has no branch for instances, Date, HtmlNode or functions
    // and returns null for them. Passing that null to the transport used to
    // crash the worker (AS_CSTRING on null). Fall back to toString so the body
    // is at least a string the transport can send.
    if (data == null) {
      _postData = ""
    } else if (data is String) {
      _postData = data
    } else {
      _postData = Json.stringify(data) || "%(data)"
    }
  }
  // An outbound request is assembled as raw header text, so a header *value*
  // carrying CRLF would append headers of the attacker's choosing to the
  // request Bialet sends (e.g. "X-Forwarded-For: 127.0.0.1", or a second Host:
  // when the value is forwarded from user input). Reject control characters,
  // blank names and names containing ':' exactly like a response header, and
  // validate the method so it cannot rewrite the request line either.
  static safeMethod(method) {
    var value = method == null ? "GET" : "%(method)".trim()
    if (value.count == 0 || value.count > 32) {
      Fiber.abort("Invalid HTTP method")
    }
    for (i in 0...value.byteCount_) {
      var byte = value.byteAt_(i)
      if (!((byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122))) {
        Fiber.abort("Invalid HTTP method")
      }
    }
    return value.upper
  }

  static safeUrl(url) {
    var value = url == null ? "" : "%(url)"
    for (i in 0...value.byteCount_) {
      var byte = value.byteAt_(i)
      if (byte <= 32 || byte == 127) {
        Fiber.abort("Invalid URL: control characters are not allowed")
      }
    }
    return value
  }

  call(url, options) {
    if (!_method) {
      _method = "GET"
    }
    // Build this call's header set in a local map: the caller's options are an
    // input, and writing the token's Authorization (or the default Content-Type)
    // into a map it reuses would send that credential to the next origin.
    var headers = {}
    var given = options["headers"]
    if (given != null) {
      // Collapse case variants of a field name onto one entry (last wins), so
      // the wire block never carries two lines the server could interpret
      // differently from this map.
      for (h in given) {
        var name = Util.headerName(h.key)
        // The transport writes the request framing and routing headers itself
        // (Host, Content-Length, Connection). A caller copy gives one message
        // two framings or two Hosts: an upstream may read the body as the start
        // of a second request. The inbound Response.header refuses the same
        // class for the same reason, so fail closed here too.
        if (Http.ownedHeaders_.contains(name.lower)) {
          Fiber.abort("Http header %(name) is set by the transport")
        }
        Util.setHeader_(headers, name, h.value)
      }
    }
    // Per-call options live in locals, not on the instance: an Http object
    // reused for another destination must not inherit the previous call's
    // credentials or body.
    var postData = options.containsKey("form") ? Util.params(options["form"]) : _postData
    var basicAuth = ""
    if (options.containsKey("form")) {
      Util.setHeader_(headers, "Content-Type", "application/x-www-form-urlencoded")
    } else if (Util.getHeader_(headers, "Content-Type") == null) {
      Util.setHeader_(headers, "Content-Type", "application/json")
    }
    if (options["token"] != null) {
      Util.setHeader_(headers, "Authorization", "Bearer %(options["token"])")
    }
    if (options["basicAuth"] != null) {
      // An explicit Authorization header wins over basicAuth, matching what
      // the libcurl path does. Emitting both put two Authorization lines on
      // the wire on Windows.
      if (Util.getHeader_(headers, "Authorization") == null) {
        basicAuth = options["basicAuth"]["username"] + ":" + options["basicAuth"]["password"]
      }
    }
    var timeout = options.containsKey("timeout") ? options["timeout"] : 0
    var connectTimeout = options.containsKey("connectTimeout") ? options["connectTimeout"] : 0
    // The option is documented as the whole call's transfer timeout. A redirect
    // chain is one call, so it gets one deadline; re-arming the timeout on every
    // hop let one call hold the only worker for eleven times the budget.
    var budget = timeout > 0 ? timeout : 20000
    var deadline = Util.monotonicMs + budget
    var method = Http.safeMethod(_method)
    var current = Http.safeUrl(url)

    // Follow redirects here, one transfer per hop, instead of in the transport:
    // the transport merges every hop's header block into one buffer, so a
    // Set-Cookie from the redirect target was stored under the host of the
    // original URL. One transfer per hop keeps each cookie with the host that
    // emitted it, and lets credentials stop at the origin that issued them.
    var hops = 0
    var sendCredentials = true
    var extraStrip = Http.normalizeStrip_(Http.stripHeaders)
    if (options.containsKey("stripHeaders")) {
      // Add to the class-wide list rather than replacing it: an absent or
      // empty per-call value must not silently disable an app-wide strip.
      for (name in Http.normalizeStrip_(options["stripHeaders"])) extraStrip.add(name)
    }
    while (true) {
      var hopTimeout = deadline - Util.monotonicMs
      if (hopTimeout <= 0) {
        // The call, not a hop, expired.
        _error = 28
        _errorMessage = "Operation timed out"
        _status = 0
        _fullHeaders = ""
        _body = ""
        break
      }
      // The native layer truncates a double to whole milliseconds and reads 0 as
      // "no timeout given"; never let a live remainder become that sentinel.
      if (hopTimeout < 1) hopTimeout = 1
      var hopHeaders = Http.headerBlock_(headers, current, sendCredentials, extraStrip)
      var response = call_(current, method, hopHeaders, postData, basicAuth,
                           hopTimeout, connectTimeout)
      _error = response[3]
      _errorMessage = response[4]
      var rawHeaders = response[1] ? response[1].trim() : ""
      if (_error == 0) {
        Http.storeCookies(rawHeaders, current)
      }
      var status = response[0]
      // Only a 3xx can redirect, and scanning the header block for Location is
      // a per-line allocation on a path that runs for every call. A transport
      // error also skips it: the hop is reported as-is.
      var location = null
      if (_error == 0 && status >= 300 && status < 400) {
        location = Http.locationOf_(rawHeaders)
      }
      if (_error != 0 || status < 300 || status >= 400 || location == null || hops >= 10) {
        _status = status
        _fullHeaders = rawHeaders
        // The body is delivered byte for byte. Trimming it silently changed
        // payloads (and broke any signature computed over the response), and
        // the rule was not documented.
        _body = response[2] ? response[2] : ""
        break
      }
      var next = Http.resolveUrl_(current, location)
      if (!Http.sameOrigin_(current, next)) {
        // Credentials, explicit cookies and basic auth belong to one origin.
        // Stop emitting them from here on; do not mutate the caller's map, and
        // do not test exact spellings (header names are case-insensitive).
        sendCredentials = false
        // The native call expects a string here, not null.
        basicAuth = ""
      }
      // curl's default: 303, and a POST answered by 301/302, continue as GET.
      if (status == 303 || ((status == 301 || status == 302) && method == "POST")) {
        method = "GET"
        postData = ""
      }
      // Every hop is a URL the transport will dial, so it passes the same gate
      // as the caller's URL: a Location is attacker-controlled text.
      current = Http.safeUrl(next)
      hops = hops + 1
    }

    _headers = {}
    if (_fullHeaders) {
      // Split each line on its first ':' instead of split(":") + join(":"): the
      // value is everything after the first separator, and the old form built
      // a one-element list per line and another per header on every call.
      for (line in _fullHeaders.split("\n")) {
        var sep = line.indexOf(":")
        if (sep < 0) {
          var name = line.trim().lower
          if (name != "") _headers[name] = ""
          continue
        }
        var headerName = line[0...sep].trim().lower
        var headerValue = line[sep + 1...line.byteCount_].trim().lower
        // A line with no field name is not a header; storing it under "" made
        // headers(null) return upstream-controlled text.
        if (headerName != "") _headers[headerName] = headerValue
      }
    }

    return _error == 0
  }

  // Header block for one transfer: caller headers plus the cookies the jar holds
  // for exactly this host. When sendCredentials is false (the redirect crossed
  // an origin), Authorization and Cookie are dropped by name, not by exact map
  // key, so every spelling stops at the origin that issued it.
  // Header names dropped when a redirect crosses an origin, on top of the
  // always-dropped Authorization, Cookie and Proxy-Authorization. A
  // caller-supplied custom auth header would otherwise follow the hop. Set
  // this in the route file (or a module it imports) before its Http.* calls,
  // or per call with the stripHeaders option: the list is per-request state.
  static stripHeaders { __stripHeaders ? __stripHeaders : [] }
  static stripHeaders=(names) { __stripHeaders = Http.normalizeStrip_(names) }

  // Header names the transport writes itself. A caller-supplied one is refused
  // by Http.call: two Content-Lengths, a Transfer-Encoding beside a
  // Content-Length, or a second Host let the upstream resolve the message
  // differently from this client.
  static ownedHeaders_ {
    return ["host", "content-length", "transfer-encoding", "connection",
            "keep-alive", "upgrade", "te", "trailer", "proxy-connection"]
  }

  static normalizeStrip_(names) {
    var list = []
    if (names == null) return list
    if (names is String) {
      list.add(names.trim().lower)
      return list
    }
    if (!(names is List)) {
      Fiber.abort("stripHeaders must be a list of header names")
    }
    for (name in names) {
      if (!(name is String)) {
        Fiber.abort("stripHeaders entries must be header names")
      }
      list.add(name.trim().lower)
    }
    return list
  }

  static headerBlock_(headers, url, sendCredentials, extraStrip) {
    var lines = []
    var hasCookie = false
    for (h in headers) {
      var name = Util.headerName(h.key)
      if (name.lower == "cookie") hasCookie = true
      if (!sendCredentials && Http.isCredentialHeader_(name, extraStrip)) continue
      lines.add("%(name): %(Util.headerValue(h.value))")
    }
    if (!hasCookie) {
      var jar = Http.jarFor(url)
      if (jar != "") {
        lines.add("Cookie: %(Util.headerValue(jar))")
      }
    }
    return lines.join("\n")
  }

  static isCredentialHeader_(name, extraStrip) {
    var n = "%(name)".trim().lower
    // These are always stripped: dropping the default set would make every
    // redirect leak them again, and Proxy-Authorization is never valid on
    // another origin's request.
    if (n == "authorization" || n == "cookie" || n == "proxy-authorization") return true
    for (h in extraStrip) {
      if (h == n) return true
    }
    return false
  }

  // Last Location header of a response block, or null when there is none.
  static locationOf_(rawHeaders) {
    var found = null
    for (line in rawHeaders.split("\n")) {
      var sep = line.indexOf(":")
      if (sep <= 0) continue
      if (line[0...sep].trim().lower != "location") continue
      found = line[sep + 1...line.byteCount_].trim()
    }
    return found
  }

  // Resolve a Location value against the URL that produced it.
  static resolveUrl_(base, location) {
    var loc = location.trim()
    if (loc == "") return base
    var lower = loc.lower
    if (lower.startsWith("http://") || lower.startsWith("https://")) {
      // A redirect never needs credentials in its authority; accepting one
      // would let this parser and libcurl disagree about the host.
      if (Http.requestAuthority_(loc).contains("@")) {
        Fiber.abort("Invalid redirect: credentials in Location")
      }
      var hash = loc.indexOf("#")
      return hash >= 0 ? loc[0...hash] : loc
    }
    var scope = urlScope_(base)
    var origin = "%(scope["scheme"])://%(scope["authority"])"
    if (loc.startsWith("//")) {
      if (Http.requestAuthority_(loc).contains("@")) {
        Fiber.abort("Invalid redirect: credentials in Location")
      }
      var hash = loc.indexOf("#")
      return "%(scope["scheme"]):" + (hash >= 0 ? loc[0...hash] : loc)
    }
    var path = scope["path"]
    var dir = "/"
    for (i in 0...path.byteCount_) {
      if (path[i] == "/") dir = path[0...i + 1]
    }
    var hash = loc.indexOf("#")
    if (hash >= 0) loc = loc[0...hash]
    if (loc.startsWith("/")) return origin + loc
    return origin + Http.normalizePath_(dir + loc)
  }

  // Collapse "." and ".." segments so a relative Location cannot walk above
  // the origin root.
  static normalizePath_(path) {
    var out = []
    for (seg in path.split("/")) {
      if (seg == "" || seg == ".") {
        if (seg == "" && out.count == 0) out.add("")
        continue
      }
      if (seg == "..") {
        if (out.count > 1) out.removeAt(out.count - 1)
        continue
      }
      out.add(seg)
    }
    var joined = out.join("/")
    if (!joined.startsWith("/")) joined = "/" + joined
    return joined
  }

  static sameOrigin_(a, b) {
    var sa = urlScope_(a)
    var sb = urlScope_(b)
    return sa["scheme"] == sb["scheme"] && sa["host"] == sb["host"] &&
           sa["port"] == sb["port"]
  }

  static jar {
    if (!__cookieJar || __cookieJar.count == 0) return ""
    var all = []
    for (jarHost in __cookieJar) {
      for (entry in jarHost.value) {
        all.add("%(entry.key)=%(entry.value["v"])")
      }
    }
    return all.join("; ")
  }
  static jarFor(url) {
    if (!__cookieJar || __cookieJar.count == 0) return ""
    var scope = urlScope_(url)
    var host = scope["host"]
    var path = scope["path"]
    var secure = scope["scheme"] == "https"
    var now = Date.tz != null ? Date.now.unix : 0
    var matched = []
    for (jarHost in __cookieJar) {
      // Host-only jar: every cookie is keyed on the host that set it, so the
      // key matches its own host exactly and nothing else.
      if (host != jarHost.key) continue
      for (entry in jarHost.value) {
        var c = entry.value
        if (c["s"] && !secure) continue
        var cp = c["p"]
        // RFC 6265 path-match: exact, or a prefix ending on a '/' boundary.
        var pathMatches = path == cp || (path.startsWith(cp) && (cp.endsWith("/") || path[cp.byteCount_] == "/"))
        if (!pathMatches) continue
        if (c["e"] > 0 && now >= c["e"]) continue
        matched.add("%(entry.key)=%(c["v"])")
      }
    }
    return matched.join("; ")
  }
  // Host-only jar: the Set-Cookie Domain attribute is ignored entirely. It
  // cannot be honoured safely without an embedded public-suffix list -- a
  // response from evil.co.uk carrying "Domain=co.uk" would scope the cookie to
  // every co.uk registrant, including the victim.co.uk the app calls next.
  // Keying every cookie on the responding host keeps the documented invariant
  // ("a cookie set by one host is never sent to a different host") and removes
  // the multi-label suffix path without shipping a suffix list.
  static storeCookies(rawHeaders, url) {
    if (rawHeaders == "") return
    // urlScope_ and the parse below used to run on every response even though
    // almost none sets a cookie. The scope is now resolved only once a
    // Set-Cookie line is actually seen.
    var scope = null
    var reqHost = ""
    if (!__cookieJar) __cookieJar = {}
    for (line in rawHeaders.split("\n")) {
      var sep = line.indexOf(":")
      if (sep <= 0) continue
      var headerName = line[0...sep].trim().lower
      if (headerName != "set-cookie") continue
      if (scope == null) {
        scope = urlScope_(url)
        reqHost = scope["host"]
      }
      var value = line[sep + 1...line.byteCount_].trim()
      var parts = value.split(";")
      // First '=' only: base64 and JWT cookie values end in '=' padding, and
      // split("=") replayed `tok=YWJjZA==` as `tok=YWJjZA`.
      var pair = parts[0]
      var pairEq = pair.indexOf("=")
      if (pairEq <= 0) continue
      var cookieName = pair[0...pairEq].trim()
      var cookie = {"v": pair[pairEq + 1...pair.byteCount_].trim(), "p": "/", "s": false, "e": 0}
      for (i in 1...parts.count) {
        var attr = parts[i].trim()
        var eq = attr.indexOf("=")
        var attrName = (eq >= 0 ? attr[0...eq] : attr).trim().lower
        var attrValue = eq >= 0 ? attr[eq + 1...attr.byteCount_].trim() : ""
        if (attrName == "domain") {
          // Deliberately ignored: see the note above storeCookies. The cookie
          // stays keyed on the responder instead of widening to a suffix.
        } else if (attrName == "path" && attrValue != "") {
          cookie["p"] = attrValue
        } else if (attrName == "secure") {
          cookie["s"] = true
        } else if (attrName == "max-age") {
          var secs = Num.fromString(attrValue)
          if (secs && Date.tz != null) cookie["e"] = Date.now.unix + secs
        }
      }
      if (!__cookieJar.containsKey(reqHost)) __cookieJar[reqHost] = {}
      __cookieJar[reqHost][cookieName] = cookie
    }
  }
  static urlScope_(url) {
    url = "%(url)"
    var scheme = "http"
    var rest = url
    var schemeEnd = url.indexOf("://")
    if (schemeEnd > 0) {
      scheme = url[0...schemeEnd].lower
      rest = url[schemeEnd + 3...url.byteCount_]
    }
    // RFC 3986: the fragment is not part of the authority, path or query, and
    // the authority ends at the first '/', '?' or '#'. libcurl parses the URL
    // the same way, so an origin comparison built on this scope agrees with the
    // host the transport will actually contact.
    var hash = rest.indexOf("#")
    if (hash >= 0) rest = rest[0...hash]
    var end = rest.byteCount_
    for (i in 0...rest.byteCount_) {
      var c = rest[i]
      if (c == "/" || c == "?") {
        end = i
        break
      }
    }
    var authority = rest[0...end]
    var path = end < rest.byteCount_ ? rest[end...rest.byteCount_] : "/"
    if (path[0] == "?") path = "/" + path
    var queryStart = path.indexOf("?")
    if (queryStart >= 0) path = path[0...queryStart]
    // A URL may carry userinfo; the transport connects to the host after the
    // last '@', so the jar key and the origin must not include it (String has no
    // lastIndexOf, so walk forward).
    var at = authority.indexOf("@")
    while (at >= 0) {
      authority = authority[at + 1...authority.byteCount_]
      at = authority.indexOf("@")
    }
    authority = authority.lower
    var host = authority
    var port = ""
    if (host.startsWith("[")) {
      var close = host.indexOf("]")
      if (close >= 0) {
        if (close + 1 < authority.count && authority[close + 1] == ":") {
          port = authority[close + 2...authority.byteCount_]
        }
        host = authority[0...close + 1]
      }
    } else {
      var colon = host.indexOf(":")
      if (colon >= 0) {
        port = host[colon + 1...host.byteCount_]
        host = host[0...colon]
      }
    }
    if (port == "") port = scheme == "https" ? "443" : "80"
    return {"scheme": scheme, "host": host, "port": port,
            "authority": "%(host):%(port)", "path": path}
  }

  // Authority text of an absolute or scheme-relative URL, used to reject a
  // redirect whose credentials would make this parser and libcurl disagree
  // about the host.
  static requestAuthority_(absolute) {
    var rest = absolute
    var schemeEnd = absolute.indexOf("://")
    if (schemeEnd > 0) rest = absolute[schemeEnd + 3...absolute.byteCount_]
    if (rest.startsWith("//")) rest = rest[2...rest.byteCount_]
    var end = rest.count
    for (i in 0...rest.count) {
      var c = rest[i]
      if (c == "/" || c == "?" || c == "#") {
        end = i
        break
      }
    }
    return rest[0...end]
  }
  static query(params) { Util.params(params) }
  static url(base, params) {
    var qs = Util.params(params)
    if (qs == "") return base
    if (base.contains("?")) return base + "&" + qs
    return base + "?" + qs
  }

  // Shortcuts (Http.get/post/put/delete) never let a request take the page
  // down: transport failures, non-2xx statuses, and anything unexpected
  // while reading the response (e.g. malformed JSON) all just return null.
  // Check Http.error / Http.errorMessage / Http.status for the last call's
  // outcome instead of wrapping every call site in its own Fiber.
  static request(url, method, data, options) {
    __http = Http.new()
    __http.method = method
    __http.postData = data
    var fiber = Fiber.new {
      if (!__http.call(url, options)) return null
      if (__http.status < 200 || __http.status >= 300) return null
      var contentType = __http.headers("content-type") || ""
      if (contentType.contains("text/json") || contentType.contains("application/json")) {
        return Json.parse(__http.body)
      }
      return __http.body
    }
    var value = fiber.try()
    __error = fiber.error ? 1 : __http.error
    __errorMessage = fiber.error ? fiber.error.toString : __http.errorMessage
    return fiber.error ? null : value
  }
  static error { __error || 0 }
  static errorMessage { __errorMessage || "" }
  static status { __http ? __http.status : 0 }
  // Shortcuts for common HTTP methods
  static get(url, options) { request(url, "GET", null, options) }
  static post(url, data, options) { request(url, "POST", data, options) }
  static put(url, data, options) { request(url, "PUT", data, options) }
  static delete(url, options) { request(url, "DELETE", null, options) }
  static get(url) { get(url, {}) }
  static post(url, data) { post(url, data, {}) }
  static post(url) { post(url, "", {}) }
  static put(url, data) { put(url, data, {}) }
  static put(url) { put(url, "", {}) }
  static delete(url) { delete(url, {}) }
}

class Cron {
  static run_(should, job) {
    if (should) {
      // A job that throws used to abort the rest of the tick, so every later
      // job silently did not run. Run it in its own fiber and report the error.
      var fiber = Fiber.new { job.call(__now) }
      var res = fiber.try()
      if (fiber.error) {
        System.print("Cron job failed: %(fiber.error)")
      } else {
        System.print("Running cron: %(res)")
      }
    }
    return should
  }
  static at(hours, minutes, dayOfWeek, job) {
    if (!__now) __now = Date.now
    return run_(__now.hours == hours && __now.minutes == minutes && __now.dayOfWeek == dayOfWeek, job)
  }
  static at(hours, minutes, job) {
    if (!__now) __now = Date.now
    return run_(__now.hours == hours && __now.minutes == minutes, job)
  }
  static every(minutes, job) {
    if (!__now) __now = Date.now
    return run_(__now.minutes % minutes == 0, job)
  }
}

class Markdown {
  static html(markdown) { html_(markdown).raw }
  static file(name) {
    var content = file_(name)
    return content is String ? content.raw : content
  }
  static list(dir) { list_(dir) }
  static meta(name) { meta_(name) }
}
