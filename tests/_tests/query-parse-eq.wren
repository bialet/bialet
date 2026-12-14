// A query value may contain '='. Parsing used to split on every '=' and keep
// only the second field, so ?x=abc== read back as "abc" and a base64 value was
// silently truncated.
var parsed = Request.parseQuery("x=abc==&y=a%3Db&flag&empty=")
Test.assert(parsed["x"] == "abc==", "query value keeps trailing '='")
Test.assert(parsed["y"] == "a=b", "query value keeps a percent-decoded '='")
Test.assert(parsed["flag"] == true, "query key without '=' is true")
Test.assert(parsed["empty"] == "", "query key with an empty value is empty")

// Cookie.parseHeader has the same bug, and Set-Cookie values in the Http jar
// are parsed the same way.
Cookie.parseHeader("tok=YWJjZA==; theme=dark")
Test.assert(Cookie.get("tok") == "YWJjZA==", "cookie value keeps base64 padding")
Test.assert(Cookie.get("theme") == "dark", "cookie value after a padded one")
Cookie.init
