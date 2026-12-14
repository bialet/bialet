// Session identifiers are adopted only when this server issued them. A client
// that planted BIALETSESSID=AAAA before logging in kept that id after login,
// because validId_ only checked the shape.
var planted = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
Cookie.parseHeader("BIALETSESSID=%(planted)")
var adopted = Session.new()
Test.assert(adopted.id != planted, "a planted id is replaced by an issued one")
Test.assert(adopted.id.count == 40, "the replacement is a minted id")

// The replacement is written down, so the id survives into the next request.
Cookie.parseHeader("BIALETSESSID=%(adopted.id)")
Test.assert(Session.new().id == adopted.id, "an issued id is adopted on the next request")
Session.destroy()
