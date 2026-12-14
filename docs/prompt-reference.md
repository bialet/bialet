# Bialet Project Development Prompt: Part 2, Reference

Part 1 is the core prompt: philosophy, Wren, structure, routing, views,
database, models, controllers, request/response and security. Everything below
is needed only when the task calls for it: auth, cron, uploads, JSON
endpoints, a full worked example, tests. The main chat does not need it up
front.

## Structuring Larger Apps

Split by concern, not by size:

- **Route files are controllers.** One `.wren` file per URL: read input, call
  the domain, `return` a component. If a route owns a `<li>` or a card that
  another route also needs, that markup is in the wrong place.
- **Components render.** One class per region of the page: `Layout` in
  `template.wren`, `Nav`, `Hud` and `Cards` in `_app/components/`, one file
  each. A component takes its data as parameters and returns an inline HTML
  block.
- **Domain classes decide.** Rules and derived values (`game.fuelLow`,
  `Mission.upcoming(limit)`) live in `_app/domain.wren`. A page's query can run
  in the route or behind a `static` domain method; it never runs inside a
  component.
- **Shared helpers:** presentation used by two components is a component
  method; a rule used by two routes is a domain method; a permission check is a
  small class such as `Auth` under `_app/`.
- **Naming:** the class names the region (`Cards`), the method names the item
  (`Cards.tool`, `Cards.mission`). Split a growing layout class into `Cards`,
  `Hud`, `Nav` and `Layout` instead of adding methods to one god class.
- **Repeated markup is app debt.** If the same card, status bar or navigation
  appears in two pages, extract a method and call it from both: the framework
  will not do it for you.

## Dates

```wren
var now = Date.new()                              // current date/time in Date.tz
var d = Date.new(2024, 9, 13, 15, 45, 30)          // explicit fields
var fromDb = Date.new(row["createdAt"])            // "YYYY-MM-DD[ HH:MM:SS]" string
var instant = Date.new(1700000000, "UTC")          // epoch SECONDS + zone (like Date.fromUnix)

d.year; d.month; d.day                             // singular
d.hours; d.minutes; d.seconds                      // plural; d.hour/.minute/.second also work
d.unix                                              // Unix timestamp (seconds)
d.format("#Y-#m-#d")                                // strftime-style tokens, # not %
d1 < d2; d1 == d2; d2 - d1; d1.diff(d2)             // comparisons; subtracting dates gives seconds
d + 86400                                           // shift the instant by 86400 seconds
d.addDays(30)                                       // calendar days: keeps the clock and zone
```

> **Note:** `Date.new(number)` reads **epoch seconds**, not a year, so
> `Date.new(d.unix)` round-trips. `+`/`-` with a number shift **seconds**;
> `d2 - d1` returns seconds (same as `.diff`); `d1 + d2` is refused because
> adding two instants has no meaning. Use `addDays(n)` for calendar days
> (leap-day, month-end and DST safe: `09:00` stays `09:00`). There is no
> `addMonths` in core: clamp the day in a helper (see
> [Recipes](https://bialet.dev/_sources/recipes.md)).

## Optional Filters Without Concatenation

The Query object forbids concatenation/interpolation, so a `WHERE` clause
that depends on which filters are present can't be built by appending SQL
fragments. Write one static query and bypass each filter with `OR` instead:

```wren
// Empty string bypasses the filter
var search = Request.get("search", "")
var users = `SELECT * FROM users WHERE (? = '' OR name LIKE '%' || ? || '%')`.fetch(search, search)

// Boolean flag bypasses the filter: tri-state "all/active/completed"
static list(filter) { `SELECT * FROM tasks
  WHERE session = ? AND (? = 1 OR finished = ?)
  ORDER BY createdAt ASC`.fetch(Session.id, filter == "all", filter == "active").to(Task) }
```

Booleans bind as `1`/`0`, so `? = 1` short-circuits the `OR` and matches every
row when the flag is true. Chain multiple filters with `AND`, each with its
own bypass, to let callers omit any combination of them.

## Shared Logic (Instead of Middleware)

There's no middleware in Bialet. Put shared logic (auth checks, rate
limiting) in a helper class under `_app/`:

```wren
// _app/auth.wren
class Auth {
  static check(apiKey) {
    if (!apiKey) return null
    return `SELECT * FROM api_keys WHERE key = ? AND active = 1`.first(apiKey)
  }

  static require() {
    var account = Auth.check(Request.header("X-Api-Key"))
    if (!account) {
      Response.status(401)
      return Response.json({"error": "Unauthorized"})
    }
    return account
  }
}
```

```wren
// send.wren: POST /send
import "_app/auth" for Auth

var account = Auth.require()
if (account is Map == false) return account  // Auth.require() returned an error response

// ... main logic
```

## Sessions and Authentication

Session data is server-side and per visitor. You always work with an
**instance** created by `Session.new()`; only a few members are static:

- static: `Session.new()`, `Session.id`, `Session.name` / `Session.name=`,
  `Session.destroy()`, `Session.rotate()`
- instance (on the object from `Session.new()`): `.id`, `.get(key)`,
  `.set(key, value)`, `.csrf`, `.csrfOk`

```wren
// Fixed PBKDF2 hash checked when the user is missing, so a failed lookup costs
// the same as a wrong password (no username oracle).
var DUMMY = "pbkdf2$600000$43c091ff44934c13a9e95332a26d058c$b980f3135aaabe051d8e26c914ba98df7349403113c425c6bee9eb22f126ae9a"

var session = Session.new()

// Login
if (Request.isPost) {
  var user = `SELECT * FROM users WHERE email = ?`.first(Request.post("email", ""))
  if (user && Util.verify(Request.post("password", ""), user ? user["password"] : DUMMY)) {
    Session.rotate()            // before any authenticated write
    session.set("userId", user["id"])
    return Response.redirect("/dashboard")
  }
}

// Check logged in (on protected pages)
if (!session.get("userId")) return Response.redirect("/login")

// Logout
Session.destroy()               // static
return Response.redirect("/")
```

> ⚠️ Pitfall: `Session.get(key)` returns `null` when the key is absent, exactly
> like `Request.post(name)`, guard it before using the value:
> `var name = session.get("name") || "guest"` or
> `session.get("name") ? ... : ...`. Calling `Session.set(...)`,
> `Session.get(...)`, `Session.csrf` or `Session.csrfOk` on the class (instead
> of on an instance) fails at runtime with
> `Session metaclass does not implement '...'`.

`Session` is also useful to scope data to an anonymous visitor without any
login system, e.g. a per-visitor todo list (here the static `Session.id` is
fine):

```wren
class Task {
  construct new(data) {
    _id = data["id"]
    _session = data["session"] || Session.id
  }
  save() { _id = `Task`.save(this) }
  static list() { `SELECT * FROM Task WHERE session = ?`.fetch(Session.id).to(Task) }
}
```

CSRF: with an instance, `session.csrf` renders a hidden input field with a
token, and `session.csrfOk` validates it when processing the submission.

## Cron

```wren
// _app/cron.wren
import "/_app/domain" for Task

// Runs when the current minute is divisible by the given value
// (safe values: 1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, anything that
// doesn't divide 60, like 90, never fires)
Cron.every(5) { |date| System.log("👋 Hello, from Cron!") }

// Runs daily at 02:00
Cron.at(2, 0) { |date| Task.clearAll() }

// Runs every Monday at 04:30 (dayOfWeek: 0=Sunday .. 6=Saturday)
Cron.at(4, 30, 1) { |date| System.log("Monday task") }
```

## File Uploads

Files are always stored in the SQLite database, never on disk.

```wren
if (Request.isPost) {
  var file = Request.file("upload_file")
  if (!file) return <p>No file was uploaded.</p>
  return <p>Uploaded: {{ file.name }}</p>
}

return <form method="post" enctype="multipart/form-data">
  <input type="file" name="upload_file" />
  <button type="submit">Upload</button>
</form>
```

Files handled via `Request.file()` are permanent by default. Create files
dynamically with `File.create(name, type, content)`; serve any stored file
with `Response.file(id)`. Unprocessed uploads and files marked with
`file.temp` are deleted automatically after a short period.

## External Imports

Import community Wren modules straight from GitHub, no package manager:

```wren
import "gh:owner/repo/path/to/file" for ClassName             // main branch
import "gh:owner/repo/path/to/file@v1.0" for ClassName as V1  // pinned tag
import "https://raw.githubusercontent.com/owner/repo/main/module.wren" for ClassName
```

The `.wren` extension is auto-appended for `gh:` imports (required for full
URLs). Modules are downloaded once and cached in `BIALET_REMOTE_MODULES`:
they never auto-update, so pin a tag for anything beyond a quick experiment.

Local project imports (`import "_app/domain"` vs `import "/_app/domain"`)
are covered in Part 1, under Imports.

## Markdown

```wren
Markdown.html("## Hello **World**!")   // renders to HTML
Markdown.file("about.md")              // reads and renders a file from the app dir
```

## JSON APIs

```wren
// api/users.wren: handles /api/users

if (Response.cors) return

var id = Request.get("id")

// GET /api/users?id=1
if (id && Request.method == "GET") {
  var user = User.find(id)
  if (!user) {
    Response.status(404)
    return Response.json({"error": "User not found"})
  }
  return Response.json({"id": user.id, "name": user.name, "email": user.email})
}

// GET /api/users
if (!id && Request.method == "GET") {
  return Response.json(User.all().map{|u| {"id": u.id, "name": u.name, "email": u.email}}.toList)
}

// POST /api/users
if (Request.method == "POST") {
  var data = Request.json()
  var user = User.new()
  user.name = data["name"]
  user.email = data["email"]

  if (!user.isValid) {
    Response.status(400)
    return Response.json({"error": "Invalid user data"})
  }

  user.save()
  Response.status(201)
  return Response.json({"id": user.id, "name": user.name})
}

Response.status(404)
return Response.json({"error": "Not found"})
```

This single-file pattern (one `.wren` file handling GET/POST/PUT/DELETE via
`Request.method`, with the resource id from a query parameter) is the
idiomatic way to build a REST endpoint in Bialet. Reach for a
`<folder>.wren` route file only when the id truly needs to live in the URL
path.

## HTMX Integration (Optional)

Full page reloads are the default. Add HTMX sparingly, only where it clearly
improves UX (inline delete, edit-in-place):

```wren
<script src="https://unpkg.com/htmx.org@1.9.10"></script>

<button hx-delete="/users/{{ user.id }}" hx-confirm="Are you sure?"
        hx-target="closest tr" hx-swap="outerHTML">Delete</button>
```

## Complete Example: Todo List App

```
todo-app/
├── _app/
│   ├── template.wren
│   ├── migration.wren
│   └── domain.wren
├── .gitignore
├── index.wren        # /: list + add form
├── toggle.wren        # POST /toggle: mark done/undone
├── delete.wren         # POST /delete: remove a task
└── css/
    └── style.css
```

```wren
// _app/migration.wren
Db.migrate("Create tasks table", `
  CREATE TABLE tasks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    description TEXT NOT NULL,
    finished BOOLEAN DEFAULT 0,
    session TEXT,
    createdAt DATETIME DEFAULT CURRENT_TIMESTAMP
  )
`)
```

```wren
// _app/domain.wren
class Task {
  construct new(data) {
    _id = data["id"]
    _description = data["description"] || ""
    _finished = data["finished"] || false
    _session = data["session"] || Session.id
    _createdAt = data["createdAt"]
    if (!_createdAt) _createdAt = Date.new().toString
  }
  static new() { Task.new({}) }

  id { _id }
  description { _description }
  createdAt { _createdAt }
  finished { _finished == "1" || _finished == true }
  description=(val) { _description = val.toString.trim() }

  save() { _id = `tasks`.save(this) }

  static toggle(id) { `UPDATE tasks SET finished = NOT finished WHERE id = ? AND session = ?`.query(id, Session.id) }

  static list() { `SELECT * FROM tasks WHERE session = ? ORDER BY createdAt ASC`.fetch(Session.id).to(Task) }
  static delete(id) { `DELETE FROM tasks WHERE id = ? AND session = ?`.query(id, Session.id) }
}
```

```wren
// _app/template.wren
class Layout {
  static page(title, content) { <!doctype html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <title>{{ title }}</title>
      </head>
      <body>
        <main>{{ content }}</main>
      </body>
    </html> }
}
```

```wren
// index.wren
import "_app/template" for Layout
import "_app/domain" for Task

if (Request.isPost) {
  var task = Task.new()
  task.description = Request.post("description", "")
  task.save()
  return Response.redirect("/")
}

var tasks = Task.list()

return Layout.page("Todo List",
  <section>
    <h1>Todo List</h1>
    <form method="post">
      <input name="description" placeholder="What needs to be done?" required />
      <button type="submit">Add</button>
    </form>
    <ul>
      {{ tasks.map{|task| <li>
        <form method="post" action="/toggle" style="display:inline">
          <input type="hidden" name="id" value="{{ task.id }}" />
          <button>{{ task.finished ? "✓" : "○" }}</button>
        </form>
        <span class="{{ task.finished ? "done" : "" }}">{{ task.description }}</span>
        <form method="post" action="/delete" style="display:inline">
          <input type="hidden" name="id" value="{{ task.id }}" />
          <button>✕</button>
        </form>
      </li>} }}
    </ul>
    {{ tasks.isEmpty && <p>No tasks yet. Add your first one above.</p> }}
  </section>)
```

```wren
// toggle.wren
import "_app/domain" for Task

var id = Request.post("id")
if (id) Task.toggle(id)
return Response.redirect("/")
```

```wren
// delete.wren
import "_app/domain" for Task

Task.delete(Request.post("id", ""))
return Response.redirect("/")
```

## Testing

Tests live in `_tests/` (the underscore keeps them off HTTP) and run with
`bialet -T`:

```bash
bialet -T            # the whole suite
bialet -T -q         # quiet, CI-friendly
```

The runner prepends its own prelude, which defines `Test`, `Tests` and
`Fixture`. Never import them, and do not check a `_tests/*.wren` file with
`bialet -t`: outside the runner the prelude does not exist, so the compiler
reports `Test: Variable is used but not defined`. The tree walk (`bialet check`)
skips `_tests/` for that reason; a test file is checked by running the suite.

Each test file is its own module: relative imports resolve from `_tests/`, and
the variables `_init.wren` declares stay visible in the file.

```wren
// _tests/cards.wren
import "../_app/components/cards" for Cards

var html = Cards.tool({"name": "Hammer", "wear": "40"}).toString
Test.assert(html.contains("Hammer"), "the card renders its name")
```

A component returns `HtmlNode`; call `.toString` before asserting on the markup.

`_tests/_init.wren`, when present, runs before every test file, inside that
file's database savepoint: seed rows and set configuration there, and keep its
top-level `var` names unique. Each file starts from the migrated database plus
what `_init.wren` seeds, and everything it writes is rolled back when the file
ends: file order does not matter.

```wren
// _tests/tasks.wren
Test.get("/").status(200).contains("Mis tareas")
Test.post("/", {"title": "Comprar pan"}).status(302)
Test.get("/").contains("Comprar pan")
```

`Fixture` builds a request without the router, for code that reads `Request` or
`Session`. Call `apply()`, then assert on `status`, `body` or `headers`:

```wren
var fixture = Fixture.post("/tasks", {"title": "Buy bread"}).apply()

Tasks.create()   // imported code reads Request.post(...)

Test.assert(fixture.status == 302, "the POST redirects")
Test.assert(fixture.header("location") == "/tasks", "it redirects to the list")
```

- **Stub outbound HTTP.** `Test.stubHttp(url, {...})` replaces the response for
  a matching URL; stubs are process-wide, so routes see them. Read
  `Test.httpCalls` and clear them with `Test.clearHttpStubs()`. An unmatched URL
  hits the real network.
- **Freeze time, seed randomness.** `Test.freezeTime(epoch)` (or a `Date`, or
  `"YYYY-MM-DD HH:MM:SS"`), `Test.unfreezeTime()`, `Test.randomSeed(n)`,
  `Test.randomSeed()`. Both reset before every file. `freezeTime` does not
  affect SQLite `datetime('now')`.
- Assert the flow the user asked for: a POST that writes, then a GET that reads
  the same value back. A page that renders is not a flow that works.
- Add a boundary case (empty table, today against a future date, the first and
  last day of a month) instead of one mid-month date.
- `Test.headers` does not exist: drop the header and assert the rest. For a
  CSRF-protected form, read the token with `var token = Test.get("/ruta").csrf()`
  and send it in the POST (`"_bialet_csrf": token`); never add a
  `Config.get("test_mode")` bypass to production code.
- Never weaken an assertion to make a red test go green.
- Keep the suite quiet: no `System.print` of whole tables and no leftover
  `debug*.wren` files.
