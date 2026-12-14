// A request target with repeated leading slashes reached the same handler as
// the canonical one, while Request.uri kept the slashes. An app guard written
// as startsWith("/admin") was bypassed by "//admin/secret".
Request.init("GET //admin/secret HTTP/1.1\nHost: x\n\n", "", "", "")
Test.assert(Request.uri == "/admin/secret", "leading double slash is collapsed")
Test.assert(Request.uri.startsWith("/admin"), "the canonical path is what a guard sees")

Request.init("GET ///a//b?x=1 HTTP/1.1\nHost: x\n\n", "", "", "")
Test.assert(Request.uri == "/a//b", "only the leading slashes are collapsed")
Test.assert(Request.get("x") == "1", "the query survives normalization")

Request.init("GET /plain HTTP/1.1\nHost: x\n\n", "", "", "")
Test.assert(Request.uri == "/plain", "a normal path is unchanged")
