# Forms

Bialet handles forms with plain HTML and a few Wren methods. A `<form>`
sends data, your `.wren` file reads it, and you decide what happens next.

## The Pattern

Every form page follows the same three steps:

```wren
if (Request.isPost) {
  // 1. Read the fields
  var name = Request.post("name") || ""

  // 2. Process (validate, save)
  `users`.save({"name": name})

  // 3. Redirect to avoid resubmission
  return Response.redirect("/users")
}

// GET: show the form
return <form method="post">
  <input name="name" />
  <button>Save</button>
</form>
```

> ⚠️ Pitfall: `Request.post(name)` returns `null` when the key is missing.
> Always guard with `|| ""` or a null check before string operations.

## Subscribe Form (POST + Validation)

A simple email subscription form with basic validation:

```wren
// subscribe.wren

var email = Request.post("email") || ""
var error = null

if (Request.isPost) {
  if (!email.contains("@")) {
    error = "Enter a valid email."
  } else {
    `INSERT INTO subscribers (email) VALUES (?)`.query(email)
    return Response.redirect("/subscribe?ok=1")
  }
}

return <main>
  <h1>Subscribe</h1>
  {{ Request.get("ok") && <p class="success">Subscribed!</p> }}
  {{ error && <p class="error">{{ error }}</p> }}
  <form method="post">
    <label>Email: <input name="email" type="email" value="{{ email }}" required /></label>
    <button>Subscribe</button>
  </form>
</main>
```

Key points:
- `Request.post("email") || ""` reads the field safely
- `!email.contains("@")` is a quick sanity check: real email validation is
  complex; this catches most typos and empty submissions in one line
- `var error = null` and `{{ error && ... }}` renders the message inline
  instead of short-circuiting with `return`
- `value="{{ email }}"` preserves the input on failed submission
- `return Response.redirect(...)` prevents resubmission on refresh
- `Request.get("ok")` shows a success message after redirect
- `type="email"` and `required` give free browser-side validation

> Never trust client-side validation alone. The `required` attribute is a
> convenience for the user, not a security boundary.

## Search Form (GET)

For search or filtering, use `GET` and read query parameters with
`Request.get()`:

```wren
// search.wren

var q = Request.get("q") || ""
var results = []

if (q != "") {
  results = `SELECT * FROM posts WHERE title LIKE ?`.fetch("%" + q + "%")
}

return <main>
  <h1>Search</h1>
  <form method="get" action="/search">
    <input name="q" value="{{ q }}" placeholder="Search posts..." />
    <button>Search</button>
  </form>

  {{ q != "" && <section>
    <p>{{ results.count }} results for "{{ q }}"</p>
    <ul>
      {{ results.map {|r| <li><a href="/post?id={{ r["id"] }}">{{ r["title"] }}</a></li> } }}
    </ul>
  </section> }}
</main>
```

Key points:
- `method="get"` puts the query in the URL (`/search?q=term`)
- `Request.get("q") || ""` avoids null: use `|| ""` before string ops
- `if (q != "")` checks if there's a search term (empty string is truthy in
  Wren, so `if (q)` doesn't work as a presence check)
- No redirect needed: GET forms are safe to refresh
- `value="{{ q }}"` preserves the search term
- Interpolation auto-escapes, so user input is safe to output directly

## Login Form (POST + CSRF + Password)

A login form with CSRF protection and password verification:

```wren
// login.wren

// A real PBKDF2 hash of an unguessable value, checked when the user is missing
// so a failed lookup costs the same as a wrong password.
var DUMMY = "pbkdf2$600000$43c091ff44934c13a9e95332a26d058c$b980f3135aaabe051d8e26c914ba98df7349403113c425c6bee9eb22f126ae9a"

var session = Session.new()
var email = Request.post("email") || ""
var error = null

if (Request.isPost) {
  if (!session.csrfOk) {
    error = "Invalid form submission."
  } else {
    var password = Request.post("password") || ""
    var user = `SELECT * FROM users WHERE email = ?`.first(email)

    // Always verify: a missing row falls back to a fixed dummy hash, so the
    // timing does not reveal which emails are registered.
    if (user && Util.verify(password, user ? user["password"] : DUMMY)) {
      Session.rotate()
      session.set("user_id", user["id"])
      return Response.redirect("/dashboard")
    }
    error = "Invalid email or password."
  }
}

return <main>
  <h1>Login</h1>
  {{ error && <p class="error">{{ error }}</p> }}
  <form method="post">
    {{ session.csrf }}
    <label>Email: <input name="email" type="email" value="{{ email }}" required /></label>
    <label>Password: <input name="password" type="password" required /></label>
    <button>Login</button>
  </form>
</main>
```

Key points:
- `Session.csrf` renders a hidden token field: put it in every
  state-changing form
- `Session.csrfOk` verifies the token on submit: check it before processing
- `Util.verify(password, hash)` checks the password against the stored hash
  (see [Security](security.md) for how to hash passwords with `Util.hash`)
- `var error` with `{{ error && <p class="error">{{ error }}</p> }}` shows
  the message inline on a single form, no duplication
- `value="{{ email }}"` preserves the email on failed login
- `Session.rotate()` mints a new session id on login, so an anonymous pre-login
  session and its CSRF token are not carried into the authenticated one. Call
  it **before** the first authenticated write; then
  `session.set("user_id", ...)` stores the user
- `return Response.redirect(...)` on success, no redirect on failure

> ⚠️ Pitfall: never store plaintext passwords. Use `Util.hash(password)` to
> create the hash, store that in the database, and verify with
> `Util.verify(password, storedHash)`. See the full [Security](security.md)
> guide for details on passwords, CSRF, and session defaults.

> ⚠️ Pitfall: a login that is not throttled is a CPU-exhaustion vector. Each
> `Util.hash`/`Util.verify` is ~100 ms of PBKDF2 by design, so a loop of POSTs
> costs the server seconds. Cap attempts per account and client before calling
> `verify`; [Login Throttling](security.md#login-throttling) has a working
> SQLite-backed limiter. `Util.verify` returns `false` for a `null` password, so
> a missing field is a failed login, not a 500.

## File Uploads

Set `enctype="multipart/form-data"` on the form. Read the file with
`Request.file()` and the text fields of the same form with `Request.post()`:

```wren
if (Request.isPost) {
  var title = Request.post("title") || ""
  var file = Request.file("attachment")
  if (file) {
    return <p>Uploaded {{ file.name }} ({{ file.size }} bytes) as "{{ title }}"</p>
  }
}

var session = Session.new()
return <form method="post" enctype="multipart/form-data">
  {{ session.csrf }}
  <input type="text" name="title" />
  <input type="file" name="attachment" />
  <button>Upload</button>
</form>
```

`session.csrfOk` works the same as in any other form.

`Request.post()` returns the text fields only. A file part never appears in it,
and `Request.body` is empty for a multipart request. Do not parse the body by
hand.

Files are stored in the SQLite database. See the [File Handling](file.md)
guide for the full API.

## Pitfalls

- **`Request.post()` returns `null`**: always `|| ""` before string ops.
- **`Request.get()` never reads the POST body**: if a form field needs to
  survive both a GET re-render and a POST submit, either read both explicitly
  (`Request.get("slug") || Request.post("slug")`) or put the value in the
  `action` URL's query string instead of a hidden field, so it's present on
  both the GET that shows the form and the POST that submits it.
- **Missing `return` before `Response.redirect()`**: the code after it still
  runs and attaches a body to the 302. Always `return Response.redirect(...)`.
- **Double-escaping with `.safe`**: `{{ }}` already escapes. Writing
  `{{ userInput.safe }}` escapes the text twice (`&amp;lt;`). Interpolate the
  raw value; use `HtmlNode` or `.raw` only for markup you intentionally trust.
- **Forgetting CSRF on state-changing forms**: `{{ session.csrf }}` in the
  form, `session.csrfOk` in the handler.
- **Plaintext passwords**: use `Util.hash` / `Util.verify`, never store raw
  passwords in the database.

## Next Steps

- [Security](security.md): CSRF, password hashing, session defaults, XSS
- [Recipes](recipes.md): one action route for shared POST buttons, and a
  multi-step form that carries its answers in the query string
- [File Handling](file.md): uploading, serving, and managing files
- [Database](database.md): saving form data with parameterized queries
- [Advanced Routing](advanced-routing.md): where to place form handlers with query params vs
  path-based routes (`<folder>.wren`)
