// Warm-VM isolation probe, part 1: leave response state behind. The worker
// pre-boots a fresh VM after every response, so the next request must not
// inherit this status, header or body.
Response.header("X-Leak", "yes")
Response.status(418)
Response.out("first-body")
return Response.out
