// A response body is a Wren byte string. The C side copied it with strlen(),
// so a NUL in the middle truncated the page while Content-Length still said
// 200 for the short body.
return "A\u0000B"
