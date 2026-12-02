Test.assert(Util.hexToDec("FF") == 255, "hexToDec uppercase")
Test.assert(Util.hexToDec("1a") == 26, "hexToDec lowercase")
Test.assert(Util.toHex(255) == "FF", "toHex")
Test.assert(Util.lpad("7", 3, "0") == "007", "lpad")
Test.assert(Util.reverse("abc") == "cba", "reverse")
Test.assert(Util.htmlEscape("<b>&\"'</b>") == "&lt;b&gt;&amp;&quot;&#x27;&lt;/b&gt;", "htmlEscape")
Test.assert(Util.urlEncode("a b&c=d?e") == "a+b\%26c\%3Dd\%3Fe", "urlEncode")
Test.assert(Util.urlDecode("a+b\%26c\%3Dd") == "a b&c=d", "urlDecode")
Test.assert(Util.secureEquals("abc", "abc"), "secureEquals equal")
Test.assert(!Util.secureEquals("abc", "abd"), "secureEquals different")
Test.assert(!Util.secureEquals(null, "abc"), "secureEquals null")
Test.assert(Util.toNum("42") == 42, "toNum string")
Test.assert(Util.toNum("nope") == 0, "toNum invalid")
Test.assert(Util.toNum(7) == 7, "toNum number")
var pos = Util.getPositionForIndex("line1\nline2", 7)
Test.assert(pos["line"] == 1, "getPositionForIndex line")
Test.assert(pos["column"] == 2, "getPositionForIndex column")

// A credential is a byte string, not a C string: every stored byte, including
// NUL, must reach the KDF. Otherwise a credential is interchangeable with its
// own prefix, and one starting with NUL collapses to the empty string.
var nulHash = Util.hash("ab\0cd")
Test.assert(Util.verify("ab\0cd", nulHash), "hash covers bytes after NUL")
Test.assert(!Util.verify("ab", nulHash), "hash does not accept the NUL prefix")
Test.assert(!Util.verify("ab\0cd", Util.hash("ab")), "verify rejects a longer credential")
Test.assert(!Util.verify("", Util.hash("\0abc")), "NUL-leading credential is not empty")

// A null credential must not silently become the four characters "null": an
// empty form field used to hash "null" and Util.verify(null, ...) matched it.
var nullHash = Fiber.new { Util.hash(null) }
nullHash.try()
Test.assert(nullHash.error != null, "hash(null) aborts")
Test.assert(!Util.verify(null, Util.hash("null")), "verify(null) rejects the string null")
Test.assert(!Util.verify("password", null), "verify with a null hash fails")
Test.assert(!Util.verify(null, null), "verify with two nulls fails")
