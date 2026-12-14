Test.get("/cookie?set=1")
  .status(200)
  .headerContains("Set-Cookie", "Path=/")
  .headerContains("Set-Cookie", "HttpOnly")
  .headerContains("Set-Cookie", "SameSite=Lax")

// A lower-case option name overrides the default attribute instead of adding a
// second, ignored one.
Test.get("/cookie?set=lowercase")
  .status(200)
  .headerContains("Set-Cookie", "SameSite=Strict")
