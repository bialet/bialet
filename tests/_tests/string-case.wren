// String.lower/upper map only ASCII and the Latin-1 blocks, but they now keep
// every unmapped code point as a verbatim slice instead of rebuilding the
// string one character at a time. The mapping itself must not change.
Test.assert("Content-Type".lower == "content-type", "lower ASCII mixed case")
Test.assert("ABC".lower == "abc", "lower ASCII uppercase")
Test.assert("abc".lower == "abc", "lower unchanged stays unchanged")
Test.assert("".lower == "", "lower empty")
Test.assert("abc".upper == "ABC", "upper ASCII")
Test.assert("AbC".lower == "abc", "lower mixed")
Test.assert("éÀZ".lower == "éàz", "lower Latin-1")
Test.assert("éàz".upper == "ÉÀZ", "upper Latin-1")
Test.assert("ÀÉÎ".lower == "àéî", "lower Latin-1 uppercase")
Test.assert("日本語".lower == "日本語", "lower leaves non-Latin text alone")
Test.assert("日本語".upper == "日本語", "upper leaves non-Latin text alone")
Test.assert("héllo wörld".lower == "héllo wörld", "lower already-lower text with accents")

// A run of unmapped characters followed by a mapped one: the slice that is
// copied verbatim must start exactly where the previous mapping ended.
Test.assert("aZbZc".lower == "azbzc", "lower every other character")
Test.assert("ZZZ".lower == "zzz", "lower maps the whole string")
Test.assert("日Z本".lower == "日z本", "lower after a multi-byte character")
Test.assert("日Z本".upper == "日Z本", "upper after a multi-byte character")
