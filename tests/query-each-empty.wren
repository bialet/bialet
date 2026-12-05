// An empty result and a comment-only statement both yield zero iterations.
var rows = 0
`SELECT n FROM q_each WHERE n > 100`.each { |row| rows = rows + 1 }
return "rows:%(rows)"
