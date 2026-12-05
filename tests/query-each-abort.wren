// A block that aborts skips the Wren-side close; the runtime must reclaim the
// cursor before the next run (the suite requests this route and then
// query-each again).
`SELECT n FROM q_each`.each { |row| Fiber.abort("stop here") }
return "unreachable"
