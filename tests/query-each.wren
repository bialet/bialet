// Query.each() streams rows without building the list. Each row is the same
// Map fetch() returns; parameters bind like every other Query method.
`DROP TABLE IF EXISTS q_each`.query()
`CREATE TABLE q_each (n INTEGER)`.query()
for (i in 1...6) { `INSERT INTO q_each (n) VALUES (?)`.query(i) }
var total = 0
var rows = 0
`SELECT n FROM q_each ORDER BY n`.each { |row|
  total = total + Num.fromString(row["n"])
  rows = rows + 1
  // A query inside the block must not disturb the cursor being iterated.
  var check = `SELECT n FROM q_each WHERE n = ?`.first(Num.fromString(row["n"]))
  if (check == null) Fiber.abort("nested query failed")
}
var filtered = 0
`SELECT n FROM q_each WHERE n > ?`.each(3) { |row| filtered = filtered + 1 }
return "rows:%(rows)|total:%(total)|filtered:%(filtered)"
