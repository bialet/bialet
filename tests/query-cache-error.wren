// A query error aborts the handler. The statement that failed must not stay in
// the cache in a way that breaks the next request.
var row = `SELECT * FROM q_no_such_table`.first()
return "unreachable:%(row)"
