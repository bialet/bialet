// Exercises the reused curl handle. Each call must start from the library
// defaults: credentials, custom headers and a POST body set by an earlier call
// must not leak into the next one (the framework keeps one handle per process
// and resets it between calls to keep the connection and DNS caches).
var target = Request.get("target")
var out = []
out.add(Http.get(target + "/echo?mode=auth",
                 {"basicAuth": {"username": "admin", "password": "secret"}}))
out.add(Http.get(target + "/echo?mode=auth"))
out.add(Http.get(target + "/echo?mode=header", {"headers": {"X-Echo": "hello"}}))
out.add(Http.get(target + "/echo?mode=header"))
var parsed = Http.post(target + "/echo?mode=json", {"k": "v"})
out.add(parsed["k"])
out.add(Http.get(target + "/echo?mode=body"))
out.add(Http.get(target + "/echo?mode=echo&msg=done"))
return out.join("|")
