// save() used to be REPLACE INTO: on a UNIQUE or primary-key conflict SQLite
// deletes the old row first, so columns missing from the map were reset to
// their defaults and ON DELETE CASCADE deleted the old row's children. A
// signup form built on the documented save() overwrote an existing account.
`DROP TABLE IF EXISTS t_save_cascade`.query
`DROP TABLE IF EXISTS t_save_accounts`.query
`CREATE TABLE t_save_accounts (id INTEGER PRIMARY KEY, email TEXT UNIQUE, role TEXT DEFAULT 'user', secret TEXT DEFAULT 'default')`.query
`CREATE TABLE t_save_cascade (id INTEGER PRIMARY KEY, user_id INTEGER REFERENCES t_save_accounts(id) ON DELETE CASCADE)`.query

var victimId = `t_save_accounts`.save({"email": "victim@x.com", "role": "admin", "secret": "s3cret"})
Test.assert(victimId != null, "save returns the new row id")
`INSERT INTO t_save_cascade (user_id) VALUES (?)`.query(victimId)
Test.assert(`SELECT COUNT(*) FROM t_save_cascade`.toNum == 1, "child row inserted")

// Same id, one column: the other columns and the child rows must survive.
var returned = `t_save_accounts`.save({"id": victimId, "role": "editor"})
Test.assert("%(returned)" == "%(victimId)", "save with an id returns that id")
var row = `SELECT * FROM t_save_accounts WHERE id = ?`.first(victimId)
Test.assert(row["role"] == "editor", "save updated the listed column")
Test.assert(row["secret"] == "s3cret", "save kept a column absent from the map")
Test.assert(row["email"] == "victim@x.com", "save kept the unique column")
Test.assert(`SELECT COUNT(*) FROM t_save_cascade`.toNum == 1,
            "save with an id did not cascade-delete the children")

// No id and a UNIQUE collision must be an error, not a silent replacement.
var clash = Fiber.new { `t_save_accounts`.save({"email": "victim@x.com", "role": "user"}) }
clash.try()
Test.assert(clash.error != null, "save without an id raises on a UNIQUE conflict")
row = `SELECT * FROM t_save_accounts WHERE id = ?`.first(victimId)
Test.assert(row["role"] == "editor", "the conflicting row was not replaced")
Test.assert(`SELECT COUNT(*) FROM t_save_cascade`.toNum == 1,
            "the conflicting save did not delete the children")

// A plain INSERT still works and returns the new id.
var otherId = `t_save_accounts`.save({"email": "other@x.com", "role": "user"})
Test.assert(otherId != null && "%(otherId)" != "%(victimId)", "second insert gets a new id")
Test.assert(`SELECT COUNT(*) FROM t_save_accounts`.toNum == 2, "two rows")

`DROP TABLE t_save_cascade`.query
`DROP TABLE t_save_accounts`.query
