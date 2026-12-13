// A request-derived value written into a response header. Used by the
// control-byte regression: the value must not truncate the header block.
Response.header("X-Echo", Request.get("v") || "")
return "ok"
