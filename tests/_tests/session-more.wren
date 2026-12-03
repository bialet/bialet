var sess = Session.new()
Test.assert(sess.id.count == 40, "Session id length")
Test.assert(Session.name == "BIALETSESSID", "Session default name")

Session.name = "TCOOKIE"
Test.assert(Session.name == "TCOOKIE", "Session rename")

sess.set("tk", "tv")
Test.assert(sess.get("tk") == "tv", "Session set/get")

// Writes must replace, not append: a key stays at exactly one row and
// get() keeps returning the latest value written.
sess.set("tk", "tv2")
sess.set("tk", "tv3")
Test.assert(`SELECT COUNT(*) FROM BIALET_SESSION WHERE id = ? AND key = 'tk'`.toNum([sess.id]) == 1,
            "Session set replaces row")
Test.assert(`SELECT val FROM BIALET_SESSION WHERE id = ? AND key = 'tk'`.val([sess.id]) == "tv3",
            "Session stores latest value")
Test.assert(sess.get("tk") == "tv3", "Session get returns latest")

// The session table must key on (id, key) so REPLACE never appends.
Test.assert(`SELECT COUNT(*) FROM pragma_table_info('BIALET_SESSION') WHERE pk > 0`.toNum >= 2,
            "Session table has a composite primary key")

// A null value must stay null: set() used to interpolate the value with
// "%(value)", which renders null as "", so the "unset" read back as an empty
// string and passed truthiness checks. It is bound as SQL NULL instead.
sess.set("nickname", null)
Test.assert(sess.get("nickname") == null, "Session null reads back null")
var nullRow = `SELECT val FROM BIALET_SESSION WHERE id = ? AND key = 'nickname'`.first([sess.id])
Test.assert(nullRow != null, "Session null value still writes a row")
Test.assert(nullRow["val"] == null, "Session null value is SQL NULL, not \"\"")
Test.assert(Session.new().get("nickname") == null, "Session null survives a new instance")

// Flags are stored as the caller's text. "0" must round-trip as "0" and not
// disappear the way a Bool false did.
sess.set("admin", "1")
Test.assert(sess.get("admin") == "1", "Session flag 1 round-trips")
sess.set("admin", "0")
Test.assert(sess.get("admin") == "0", "Session flag 0 round-trips")
Test.assert(Session.new().get("admin") == "0", "Session flag 0 survives a new instance")

// A Bool is refused rather than stringified: "" / "false" / "0" are read
// differently by different callers, so the caller has to choose "1" or "0".
var boolFiber = Fiber.new { sess.set("admin", true) }
boolFiber.try()
Test.assert(boolFiber.error != null, "Session.set refuses a Bool")
Test.assert(sess.get("admin") == "0", "Refused Bool write leaves the stored value")

Session.destroy()
Test.assert(Session.name == "TCOOKIE", "Session destroy keeps name")
