`CREATE TABLE IF NOT EXISTS t_dbmore (id INTEGER PRIMARY KEY, name TEXT, value TEXT)`.query
`DELETE FROM t_dbmore`.query
`DELETE FROM BIALET_MIGRATIONS WHERE version = 't-dbmore-migration'`.query
`DELETE FROM BIALET_MIGRATIONS WHERE version = 't-dbmore-cb'`.query
`DELETE FROM BIALET_MIGRATIONS WHERE version = 't-dbmore-date'`.query

var inserted = Db.save("t_dbmore", {"name": "alpha", "value": "v1"})
Test.assert(inserted != null, "Db.save returns id")
Test.assert(`SELECT * FROM t_dbmore WHERE name = 'alpha'`.first["value"] == "v1", "Db.save inserted row")

Db.delete("t_dbmore", inserted)
Test.assert(`SELECT COUNT(*) FROM t_dbmore`.toNum == 0, "Db.delete removed row")

Db.migrate("t-dbmore-migration", `INSERT INTO t_dbmore (name, value) VALUES ('migrated', 'yes')`)
Test.assert(`SELECT COUNT(*) FROM t_dbmore WHERE name = 'migrated'`.toNum == 1, "Db.migrate ran")
Db.migrate("t-dbmore-migration", `INSERT INTO t_dbmore (name, value) VALUES ('again', 'no')`)
Test.assert(`SELECT COUNT(*) FROM t_dbmore WHERE name = 'migrated'`.toNum == 1, "Db.migrate runs once")

Db.migrate("t-dbmore-cb", Fn.new { `INSERT INTO t_dbmore (name, value) VALUES ('cb', 'ran')`.query })
Test.assert(`SELECT COUNT(*) FROM t_dbmore WHERE name = 'cb'`.toNum == 1, "Db.migrate callback")

// Db.migrate runs its callback after Db.init has initialized Date, so
// Date.new() and date arithmetic work there instead of crashing the process.
Db.migrate("t-dbmore-date", Fn.new {
  var today = Date.new()
  Test.assert(today is Date, "Date.new works in a migrate callback")
  Test.assert(today.year >= 2020, "migrate callback sees a real date")
  `INSERT INTO t_dbmore (name, value) VALUES ('dated', ?)`.query(today.toString)
})
Test.assert(`SELECT COUNT(*) FROM t_dbmore WHERE name = 'dated'`.toNum == 1, "migrate callback inserted a date")

// A statement that fails must surface as an error and must not record the
// version: Db.migrate uses that row to skip work, so a failed migration marked
// as applied could never be retried. This covers both the SQL-string form and
// a callback whose query fails.
`DROP TABLE IF EXISTS t_dbmore_fail`.query
var failingSql = Fiber.new {
  Db.migrate("t-dbmore-fail", "CREATE TABLE t_dbmore_fail (id INTEGER); CREATE TABLE broken (")
}
failingSql.try()
Test.assert(failingSql.error != null, "a failed migration raises an error")
Test.assert(`SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 't-dbmore-fail'`.toNum == 0,
            "a failed migration is not recorded")

var failingCallback = Fiber.new {
  Db.migrate("t-dbmore-fail-cb", Fn.new { `INSERT INTO t_missing (x) VALUES (1)`.query })
}
failingCallback.try()
Test.assert(failingCallback.error != null, "a failed callback migration raises an error")
Test.assert(`SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 't-dbmore-fail-cb'`.toNum == 0,
            "a failed callback migration is not recorded")

`INSERT INTO BIALET_SESSION (id, key, val, updatedAt) VALUES ('t-old', 'k', 'v', '2020-01-01')`.query
Db.clean
Test.assert(`SELECT COUNT(*) FROM BIALET_SESSION WHERE id = 't-old'`.toNum == 0, "Db.clean removed old session")

// The documented list form of Db.migrate: queries applied in order, recorded
// once. A List used to be stringified into "[instance of Query, ...]".
`DROP TABLE IF EXISTS t_dbmore_array`.query
`DELETE FROM BIALET_MIGRATIONS WHERE version = 't-dbmore-array'`.query
Db.migrate("t-dbmore-array", [
  `CREATE TABLE t_dbmore_array (n INTEGER)`,
  `INSERT INTO t_dbmore_array (n) VALUES (1)`,
  `INSERT INTO t_dbmore_array (n) VALUES (2)`
])
Test.assert(`SELECT COUNT(*) FROM t_dbmore_array`.toNum == 2, "Db.migrate list form ran every query")
Test.assert(`SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 't-dbmore-array'`.toNum == 1,
            "Db.migrate list form recorded once")

// Foreign keys are on by default, so an orphan row is refused.
Test.assert(`PRAGMA foreign_keys`.toNum == 1, "foreign_keys pragma is on")
`DROP TABLE IF EXISTS t_child`.query
`DROP TABLE IF EXISTS t_parent`.query
`CREATE TABLE t_parent (id INTEGER PRIMARY KEY)`.query
`CREATE TABLE t_child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES t_parent(id))`.query
var orphan = Fiber.new { `INSERT INTO t_child (parent_id) VALUES (999)`.query }
orphan.try()
Test.assert(orphan.error != null, "an orphan row is rejected")

// A trailing comment is not a second statement: refusing it would reject a
// valid query (and, at startup, abort a migration).
Test.assert(`SELECT 42 AS v; /* trailing note */`.first()["v"] == "42",
            "a trailing block comment is allowed")
Test.assert(`SELECT 43 AS v;`.first()["v"] == "43",
            "a trailing semicolon still takes a LIMIT")

// 2^63 is exactly representable as a double; casting it to int64 landed on
// INT64_MIN, so the stored value became negative.
`DROP TABLE IF EXISTS t_bigint`.query
`CREATE TABLE t_bigint (v)`.query
`INSERT INTO t_bigint (v) VALUES (?)`.query(9223372036854775808)
Test.assert(Num.fromString(`SELECT v FROM t_bigint`.first()["v"]) > 0,
            "a value at 2^63 does not wrap negative")

// The authorizer denies SQL that writes outside this database even without
// ATTACH. VACUUM INTO copies the whole file (sessions, password hashes).
var vacuumPath = "/tmp/bialet-authorizer-should-not-exist.db"
var vacuum = Fiber.new { Query.fromString("VACUUM INTO '%(vacuumPath)'", []) }
vacuum.try()
Test.assert(vacuum.error != null, "VACUUM INTO is denied")
var attach = Fiber.new { Query.fromString("ATTACH DATABASE '%(vacuumPath)' AS x", []) }
attach.try()
Test.assert(attach.error != null, "ATTACH is denied")

// A "--" inside a string literal is not a comment: Query.first must still be
// allowed to append LIMIT 1 (and a real trailing comment must not swallow it).
Test.assert(!Query.endsInComment_("SELECT * FROM t WHERE c = '--'"),
            "-- inside a string literal is not a comment")
Test.assert(Query.endsInComment_("SELECT 1 -- trailing"),
            "an unterminated line comment is detected")
Test.assert(!Query.endsInComment_("SELECT 1 /* closed */"),
            "a closed block comment does not swallow a trailing LIMIT")
Test.assert(Query.endsInComment_("SELECT 1 /* open"),
            "an open block comment is detected")

// A refused multi-statement query reports why instead of "not an error".
var multi = Fiber.new { Query.fromString("SELECT 1 AS a; SELECT 2 AS b", []) }
multi.try()
Test.assert(multi.error != null, "two statements are refused")
Test.assert("%(multi.error)".contains("Only one statement per query"),
            "the multi-statement error names the reason")
Test.assert(Query.hasTopLevelSemicolon_("SELECT 1; /* note */"),
            "a semicolon before a trailing comment is detected")
Test.assert(!Query.hasTopLevelSemicolon_("SELECT ';' AS semi"),
            "a semicolon inside a string is not a terminator")
