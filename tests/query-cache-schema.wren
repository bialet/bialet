// DROP/CREATE on every request: the cached SELECT must re-prepare against the
// new schema (prepare_v2 does it) instead of failing with "no such table".
`DROP TABLE IF EXISTS q_schema`.query()
`CREATE TABLE q_schema (a INTEGER)`.query()
`INSERT INTO q_schema (a) VALUES (5)`.query()
var row = `SELECT a FROM q_schema`.first()
return "schema:%(row["a"])"
