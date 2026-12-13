// Query.each() prepares a streaming statement, binds the parameters, and frees
// the BialetQuery that owns the bound strings before the first step. The bind
// must therefore copy the value (SQLITE_TRANSIENT); a static pointer made
// SQLite compare or store freed heap bytes.

`CREATE TABLE IF NOT EXISTS t_query_each (id INTEGER PRIMARY KEY, v TEXT)`.query
`DELETE FROM t_query_each`.query
`INSERT INTO t_query_each (v) VALUES ('old')`.query

`UPDATE t_query_each SET v = ?`.each(["safe"]) {|row| }
Test.assert(`SELECT v FROM t_query_each`.first["v"] == "safe",
            "Query.each binds a String parameter for an UPDATE")

var seen = []
`SELECT ? AS v`.each(["text"]) {|row| seen.add(row["v"]) }
Test.assert(seen.count == 1 && seen[0] == "text",
            "Query.each binds a String parameter for a SELECT")
