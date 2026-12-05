// A response header value is bytes. The parser sliced to String.count (code
// points), so a value with two multibyte characters lost its tail; the header
// map must return the value byte for byte.
var target = Request.get("target")
var call = Http.new()
call.call(target + "/echo?mode=utf8", {})
return call.headers["x-utf8"]
