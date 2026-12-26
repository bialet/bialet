// Echo server used by the outbound HTTP (Http.*) tests. The default behavior
// returns the request method; the "mode" query parameter enables test helpers:
//   mode=header    -> returns the value of the X-Echo request header
//   mode=auth      -> returns the raw Authorization header (Basic auth)
//   mode=json      -> echoes the JSON body back as a JSON response
//   mode=status    -> sets the response status from the "code" parameter
//   mode=setcookie -> sets a Set-Cookie header and returns "set"
//   mode=cookie    -> returns the Cookie header received
//   mode=form      -> echoes back the "k" and "v" form fields
//   mode=echo      -> returns the "msg" query parameter
//   mode=utf8      -> sets a UTF-8 header, returns "ok"
//   mode=api       -> returns the small JSON fixture Http tests read
var mode = Request.get("mode")

if (mode == "header") return Request.header("x-echo") || "no-header"
if (mode == "auth") return Request.header("authorization") || "no-auth"
if (mode == "proxyauth") return Request.header("proxy-authorization") || "no-auth"
if (mode == "apikey") return Request.header("x-api-key") || "no-auth"
if (mode == "json") {
  Response.json(Json.parse(Request.body))
  return
}
if (mode == "status") {
  var code = Request.get("code") || "200"
  Response.status(Num.fromString(code))
  return code
}
if (mode == "setcookie") {
  var cookieName = Request.get("name") || "session"
  var cookieValue = Request.get("value") || "abc123"
  var cookieHeader = "%(cookieName)=%(cookieValue)"
  if (Request.get("path")) cookieHeader = cookieHeader + "; Path=%(Request.get("path"))"
  if (Request.get("domain")) cookieHeader = cookieHeader + "; Domain=%(Request.get("domain"))"
  if (Request.get("maxage")) cookieHeader = cookieHeader + "; Max-Age=%(Request.get("maxage"))"
  if (Request.get("secure")) cookieHeader = cookieHeader + "; Secure"
  Response.header("Set-Cookie", cookieHeader)
  return "set"
}
if (mode == "cookie") return Request.header("cookie") || "no-cookie"
if (mode == "body") return Request.body
if (mode == "redirect") {
  // 302 to an absolute URL in "to", or to a same-origin path by default.
  var to = Request.get("to") || "/echo?mode=echo&msg=redirected"
  Response.status(302)
  Response.header("Location", to)
  return
}
if (mode == "redirect-echo") {
  // Fixed same-origin redirect used by the follow test (no percent-escapes:
  // this dialect reads "%" inside a literal as an interpolation).
  Response.status(302)
  Response.header("Location", "/echo?mode=echo&msg=redirected")
  return
}
if (mode == "redirect-auth") {
  // 302 to another host's auth-echo endpoint: a credential header must not
  // follow the redirect across the origin. The echoed header defaults to
  // Authorization; a test can ask for another one (proxyauth).
  Response.status(302)
  var echoed = Request.get("echo") || "auth"
  Response.header("Location", "http://%(Request.get("to"))/echo?mode=%(echoed)")
  return
}
if (mode == "redirect-set") {
  // 302 to another host's cookie-setting endpoint: the Set-Cookie must stay
  // with the host that emitted it.
  Response.status(302)
  Response.header("Location", "http://%(Request.get("to"))/echo?mode=setcookie")
  return
}
if (mode == "form") return "%(Request.post("k") || "no-k")=%(Request.post("v") || "no-v")"
if (mode == "echo") return Request.get("msg") || "empty"

if (mode == "utf8") {
  Response.header("X-Utf8", "ñandú-ñ")
  return "ok"
}
if (mode == "api") {
  Response.json(Json.parse("[{\"name\":\"Adeel Solangi\"}]"))
  return
}
if (Request.isPost) return "POST"
if (Request.method == "PUT") return "PUT"
if (Request.method == "DELETE") return "DELETE"
return "GET"
