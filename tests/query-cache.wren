// Exercises the per-process prepared-statement cache. The same SQL text is
// bound with a number and then a string, then with fewer parameters than the
// previous call: a reused statement that does not clear its bindings, or that
// is finalized while still cached, shows up as a stale value or a 500.
`CREATE TABLE IF NOT EXISTS q_cache (name TEXT)`.query()
var num = `SELECT ? AS v`.first(7)["v"]
var str = `SELECT ? AS v`.first("hola")["v"]
var one = `SELECT ? AS a, NULL AS b`.first(9)["a"]
`INSERT INTO q_cache (name) VALUES (?)`.query("x")
var idok = Num.fromString(`SELECT last_insert_rowid() AS v`.first()["v"]) > 0
var cnt = Num.fromString(`SELECT COUNT(*) AS n FROM q_cache`.first()["n"]) > 0
return "num:%(num)|str:%(str)|one:%(one)|idok:%(idok)|cnt:%(cnt)"
