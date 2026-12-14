# Database

Bialet includes the [SQLite](https://www.sqlite.org/) library for its database.

## Configuration

There is no configuration other than naming the database file.

The default database name is `_db.sqlite3` placed in the root directory.

To change the name of the database, set the `-d` option.

For production, enable Write-Ahead Logging with the `-w` flag to allow
concurrent reads and writes without blocking. See the
[Deployment Guide](sqlite-wal-mode-production) for details.

To keep the database out of the app tree (a static site, a local preview), start
with `-n` / `--no-db`. Bialet uses a throwaway file in the system temp directory
and unlinks it on exit. See [Options](usage.md#options).

**There is no integration with other databases at the moment.**

## Query Object

Use backticks to surround SQL statements `` ` ` ``.

The Query object provides several methods to retrieve results:

- `query()`: Returns the last inserted id if the query was an `INSERT` statement.
- `fetch()`: Returns the result of the query as an array (List object).
- `first()`: Returns the first result of the query as an object (Map object).
- `each(fn)`: Streams the result one row at a time, calling the block with a
  Map per row, without building the whole list. Use it for large `SELECT`s
  (exports, backfills, reports) where `fetch()` would hold every row in memory
  at once. A failure inside the block (an abort, a bad query) does not leak the
  cursor: the runtime closes it. Do not write to the tables the query reads
  from inside the block, and do not `return` from the block expecting the loop
  to stop; use a condition in the block instead.
- `val()`: Returns the value of the first column as a string.
- `toNum()`: Returns the value of the first column as a number.
- `toBool()`: Returns the value of the first column as a boolean.

Additional methods available on Query objects:
- `save(values)`: Insert or update a row. Called on a table name: `` `users`.save(values) ``. See [Insert and Update](#insert-and-update).
- `order(column, direction, allowedColumns, limit)`: Append a safe ORDER BY clause. See [Safe Sorting](#safe-sorting-with-order).
- `to(Class)`: Map results to domain class instances. See [Mapping to Domain Classes](#mapping-results-to-domain-classes).

The `first()`, `val`, `toNum`, and `toBool` methods automatically add a
`LIMIT 1` clause to a `SELECT` that does not already have one. Do not add your
own `LIMIT` for them: an existing top-level `LIMIT` is detected and the query is
left untouched, so `.first()` on `... LIMIT 1` is safe.

You can't concatenate strings or use interpolations with the Query object. When
you need to add parameters, use placeholders `?` and send the parameters to the
method.

All methods receive the following parameters:

- `()`: No parameters.
- `(params)`: An array of parameters.
- `(param1)`: Any non-array parameter is bound as one value.
- `(param1, param2)`: Bind each parameter in order.
- `(param1, ..., param7)`: Up to seven positional parameters.

Null and Bool bind as SQL NULL and 0/1, a Wren Num binds as INTEGER when it is
integral and REAL otherwise, and a String binds as text. Values that are not
one of those (a Date, an HtmlNode) are stringified with `toString`. Results come
back as text: convert with `Num.fromString(row["count"])`.

The number of parameters must match the number of `?` placeholders. A mismatch
is an error instead of binding nothing, which used to leave every placeholder
NULL.

Methods accept at most **seven** positional parameters. More than seven must be
passed as an array (`([param1, ..., param8])`).

They can also be used as a property: `.query`, `.fetch`, `.first`, `.val` and
`.toNum`.

```wren
// This will fail
var id = 1
`SELECT * FROM users WHERE id = %(id)`.first(id)

// This is the correct way
var id = 1
`SELECT * FROM users WHERE id = ?`.first(id)

// Also works
var id = 1
var params = [id]
`SELECT * FROM users WHERE id = ?`.first(params)

// Give me the name only
var name = `SELECT name FROM users WHERE id = ?`.val(id)

// Give the current day of the year
var day = `SELECT strftime('%j', 'now')`.toNum

// Save a Map to a table: INSERT if no id, UPDATE if id present
var id = `users`.save({"name": "John", "email": "john@example.com"})
```

`each()` takes the same parameters and then the block. This walks a large
result without ever holding it in memory:

```wren
var total = 0
`SELECT amount FROM orders WHERE userId = ?`.each(42) { |row|
  total = total + Num.fromString(row["amount"])
}
```

(safe-sorting-with-order)=

## Safe Sorting with .order()

The `.order()` method adds ORDER BY clauses safely. It validates column names
against an allowed list and normalizes the sort direction.

```wren
order(column, direction, allowedColumns)
order(column, direction, allowedColumns, limit)
```

Parameters:
- `column`: The column name to sort by
- `direction`: Sort direction ("asc" or "desc", case-insensitive)
- `allowedColumns`: Optional list of allowed column names for validation (can be null)
- `limit`: Optional number of results to limit (only added if > 0)

The method returns a new Query object with the ORDER BY clause appended. If the column is not in the allowed list, it defaults to the first allowed column. The direction is automatically validated and normalized to uppercase.

```wren
// Basic usage
var users = `SELECT * FROM users`.order("name", "asc", null).fetch

// With validation - only allow specific columns
var allowedSorts = ["id", "name", "email", "created_at"]
var sortCol = Request.get("sort") ? Request.get("sort") : "id"
var sortDir = Request.get("order") ? Request.get("order") : "asc"

var users = `SELECT * FROM users`.order(sortCol, sortDir, allowedSorts).fetch

// Combined with filtering: see Optional Filters Without Concatenation below
// for why the WHERE clause is written this way
var search = Request.get("search") ? Request.get("search") : ""
var users = `
  SELECT * FROM users 
  WHERE (? = '' OR name LIKE '%' || ? || '%')
`.order(sortCol, sortDir, allowedSorts).fetch([search, search])

// With limit for pagination
var topUsers = `SELECT * FROM users`.order("score", "desc", ["score", "created_at"], 10).fetch

// Invalid columns are rejected
var users = `SELECT * FROM users`.order("malicious_col", "desc", ["id", "name"]).fetch
// Will use "id" instead of "malicious_col"
```

This method is especially useful for REST APIs. Sort parameters there come from
user input, and the allowed list prevents SQL injection through column names. For paginating sorted results, combine with `LIMIT`/`OFFSET` as shown in the [Pagination](#pagination) section.

(optional-filters)=

## Optional Filters Without Concatenation

Since the Query object rejects string concatenation and interpolation (see
above), a query whose `WHERE` clause changes shape depending on which filters
the caller supplies can't be assembled by appending SQL fragments. Instead,
write one static query and put a bypass condition in front of each filter, so
`OR` short-circuits it away when the filter doesn't apply:

```wren
// Search box that matches everything when empty
var search = Request.get("search") || ""
var users = `
  SELECT * FROM users WHERE (? = '' OR name LIKE '%' || ? || '%')
`.fetch(search, search)
```

The same technique works with a boolean flag instead of an empty string:
useful for a tri-state filter like "all / active / completed":

```wren
// filter is "all", "active", or "completed"
static list(filter) { `
  SELECT * FROM tasks
  WHERE session = ? AND (? = 1 OR finished = ?)
  ORDER BY createdAt ASC
`.fetch(Session.id, filter == "all", filter == "active").to(Task) }
```

`filter == "all"` and `filter == "active"` are Booleans, bound as `1`/`0`.
When the first is `1` (filter is `"all"`), `? = 1` is true and the `OR` makes
the whole condition true for every row, so `finished` is never checked. When
it's `0`, the clause falls through to `finished = ?`, which compares against
the second Boolean (`true` for `"active"`, `false` for `"completed"`).

Chain independent filters with `AND`, each with its own bypass, to let
callers omit any combination of them:

```wren
var name = Request.get("name") || ""
var minAge = Request.get("minAge") || ""
var users = `
  SELECT * FROM users
  WHERE (? = '' OR name LIKE '%' || ? || '%')
    AND (? = '' OR age >= ?)
`.fetch([name, name, minAge, minAge])
```

The query stays static regardless of how many filters are active: safe from
injection, and readable as a single SQL statement instead of a string built
up in pieces.

(pagination)=

## Pagination

Use `LIMIT` and `OFFSET` with parameterized queries to paginate results. Always pass them as `?` placeholders, never concatenate them into the query
string. That prevents SQL injection through user-controlled numbers.

Count total rows separately when you need metadata like total pages:

```wren
// Read page/limit from request (defaults: page 1, 20 per page)
var page = Num.fromString(Request.get("page") ? Request.get("page") : "1")
var limit = Num.fromString(Request.get("limit") ? Request.get("limit") : "20")
var offset = (page - 1) * limit

// Count total rows
var total = `SELECT COUNT(*) FROM users`.toNum

// Fetch one page
var users = `SELECT * FROM users ORDER BY id LIMIT ? OFFSET ?`.fetch([limit, offset])

// Common REST API pattern: return data + pagination metadata
Response.json({
  "data": users,
  "pagination": {
    "page": page,
    "limit": limit,
    "total": total,
    "pages": ((total + limit - 1) / limit).floor
  }
})
```

> **Note:** column values from queries come back as **strings**. Use `.toNum` to get a numeric value directly (as with `COUNT` above), or `Num.fromString()` to convert individual columns. See the Data Types section below for details. `Num.fromString(null)` and an unparseable string both return null, so coalesce with `|| 0` before arithmetic.

For a quick "top N" query without counting, use `.order()` with its optional limit parameter instead of manual `LIMIT`/`OFFSET`:

```wren
var topUsers = `SELECT * FROM users`.order("score", "desc", ["score", "created_at"], 10).fetch
```

See [Safe Sorting](#safe-sorting-with-order) for the full `.order()` API. It
validates sort columns against an allowed list, which matters when they come
from user input.

(mapping-results-to-domain-classes)=

## Mapping to Domain Classes

Use `.to(Class)` to convert query results into instances of a domain class.
The method calls `Class.new(row)` for each row, where `row` is a Map whose
keys are column names and values are the column values returned by the query.

The constructor receives the Map and assigns fields. Each key in the Map
is a column name: the constructor reads the values it needs by name. See
[Model Requirements](#model-requirements) for the conventions classes must
follow.

```wren
class User {
  construct new(data) {
    _id = data["id"]
    _name = data["name"] || ""
    _email = data["email"] || ""
  }
  
  id { _id }
  name { _name }
  email { _email }
}

// Single result: returns a class instance or null
var user = `SELECT * FROM users WHERE id = ?`.first(1).to(User)

// Multiple results: returns a List of class instances
var users = `SELECT * FROM users`.fetch.to(User)
```

The `.to(Class)` method works on:

- `.first()` results: calls `Class.new(map)`, returns the instance or null
- `.fetch()` results: maps each row through `Class.new(row)`, returns a List
- Any Map directly: `someMap.to(User)` creates a single instance
- Any List of Maps: `listOfMaps.to(User)` creates a List of instances

(insert-and-update)=

## Insert and Update

Use `save()` on a table name to persist an object. The method inspects the
`id` field:

- **No `id`** → INSERT (creates a new row)
- **Has `id`** → UPSERT on the primary key (updates the existing row)

`save()` works with both Map objects and class instances. It returns the
row id.

With an `id`, the write is `INSERT ... ON CONFLICT(id) DO UPDATE`: only the
columns in the value are changed, and every other column keeps its value. The
older implementation used `REPLACE INTO`, which deletes the conflicting row
first, so columns not present in the map were reset to their defaults and
`ON DELETE CASCADE` foreign keys fired.

Without an `id`, a column that violates a `UNIQUE` constraint raises the
constraint error instead of replacing the row that already holds the value.
Handle that case explicitly, or look the row up first:

```wren
var existing = `SELECT * FROM users WHERE email = ?`.first(email)
if (existing != null) {
  // update the row the email belongs to, or show "email already in use"
} else {
  `users`.save({"email": email, "name": name})
}
```

```wren
// INSERT: new object, no id
var user = User.new()
user.name = "John"
user.email = "john@example.com"
var id = `users`.save(user)

// UPDATE: fetch existing, modify, save
var user = `SELECT * FROM users WHERE id = ?`.first(1).to(User)
user.name = "John Doe"
`users`.save(user)
```

You can also use raw SQL `INSERT` or `UPDATE` statements:

```wren
var id = `INSERT INTO users (name, email) VALUES (?, ?)`.query("John", "john@example.com")
```

(model-requirements)=

## Model Requirements

Classes used with `.to(Class)` and `save()` must follow two conventions.
These are Bialet requirements: Wren itself imposes no such rules.

**The constructor must accept a Map.** `.to(Class)` calls `Class.new(row)`,
passing the row data as a Map whose keys are column names. The constructor
is responsible for reading the values it needs from that Map:

```wren
class Rectangle {
  construct new(data) {
    _width = data["width"]
    _height = data["height"]
  }

  area() { _width * _height }
}
```

**Every field represents a database column.** When `save()` is called, it
persists every field of the object. Computed values must therefore be
methods, not fields. A method does not participate in persistence and can be
used freely for business logic.

```wren
// Wrong: "area" is a field, save() would try to write it as a column
class Rectangle {
  construct new(data) {
    _width = data["width"]
    _height = data["height"]
    _area = data["area"]
  }
}

// Correct: area() is a method, not persisted
class Rectangle {
  construct new(data) {
    _width = data["width"]
    _height = data["height"]
  }

  area() { _width * _height }
}
```

> ⚠️ Pitfall: `save()` on a class instance persists exactly one value per
> underlying field (`_width`, `_height`, ...), in the order those fields are
> first referenced in the class body, **not** one per getter. In practice
> this means every real table column needs a corresponding field, or
> `save()` fails with a SQLite error like `table users has 5 columns but 3
> values were supplied`. The safest way to guarantee this is to define a
> getter for *every* column, even ones you don't otherwise need to read
> (`createdAt { _createdAt }` is enough: you don't have to assign
> `_createdAt` in the constructor for it to count towards the field total,
> though it will insert as `null` if you never do). Add a new column later
> and forget its getter, and every `save()` on that class starts failing.
>
> A getter that evaluates to `null` also defeats a `DEFAULT` on that
> column: SQLite only applies `DEFAULT` when a column is *omitted* from the
> `INSERT`, not when it's explicitly set to `NULL`, and `save()` always
> supplies every field. For a column like `createdAt DATETIME DEFAULT
> CURRENT_TIMESTAMP`, set the real value yourself when the field is empty
> instead of relying on the table default:
> ```wren
> _createdAt = data["createdAt"]
> if (!_createdAt) _createdAt = Date.new().toString
> ```

## Data Types and BLOB Support

SQLite supports several data types including TEXT, INTEGER, REAL, BLOB, and
NULL.

**Important**: When accessing column values from query results (`.fetch()`,
`.first()`), all values are returned as **strings**. Use the following methods
for numeric access:

- `.toNum()`: returns the first column value as a number. Most common for
  `COUNT(*)`, `SUM()`, and other aggregate queries. A NULL result (for example
  `MAX()` over an empty table) and a non-numeric value become `0`, so it is
  safe to do arithmetic on the result. A raw column from `.first()` is still
  `null`; use `COALESCE(...)` in SQL if you add to it directly.
- `.val()` + `Num.fromString()`: manually convert a string column to a number
- `.toBool()`: returns the first column value as a boolean

```wren
var count = `SELECT COUNT(*) as c FROM votes`.toNum    // returns a number
var age = Num.fromString(row["age"])                    // manual conversion
var active = `SELECT active FROM users WHERE id = ?`.toBool(1)  // returns boolean
```

The [Pagination](#pagination) section shows this in practice: `.toNum` for
`COUNT` totals, `Num.fromString` for converting `page`/`limit` parameters
from the query string.

**Note on BLOB data**: While BLOB (Binary Large Object) data is retrieved
correctly from SQLite, it may not be properly handled when passed to Wren code
due to Wren's string representation. If you need to work with binary data,
consider encoding it as base64 or using another text-based representation.

## Migrations

The migration file can be in the root and be called `_migration.wren` or be
inside the `_app` folder, `_app/migration.wren`.

This script will be run every time the application starts and also when a Wren
file is updated. Start the server with `--no-watch` to stop the save-triggered
run: migrations still run once at startup, but editing the file then needs a
restart to apply. See [Editing migrations without applying them](usage.md#editing-migrations-without-applying-them).
For a complete migration example in the context of a REST API,
see the [Building REST APIs](rest-api.md) guide.

```wren

Db.migrate("Name of the migration", `SOME QUERY`)
```

Check a migration before it runs with `bialet -t _migration.wren`. It compiles
the file and asks SQLite to parse every backtick literal without executing
anything, so a duplicated `LIMIT` or another syntax error fails the check. It
ignores missing table and column errors, so a `CREATE TABLE` followed by an
`INSERT` still passes on a fresh database. While drafting a migration, serve
with `--no-watch` to stop the save-triggered run, check the file with `-t`, then
restart the server to apply it.

Under `bialet -T`, the runner applies the migrations once before any test file,
then runs each file inside a savepoint that is rolled back when the file
finishes. Nothing a test writes survives the run, so a test is free to change
rows. See [Testing in Bialet](tests.md#database-isolation).

### Migration SQL Pitfall

> ⚠️ Pitfall: the SQL argument must be a backtick query literal, not a
> double-quoted string. A Wren double-quoted string cannot span lines, so a real
> newline inside one fails with `Unterminated string.`, and it usually reports
> a second `Expect ')' after arguments.` at the next line, because the call is
> left incomplete.

```wren
// Wrong: a double-quoted Wren string is single-line.
Db.migrate("init", "CREATE TABLE t (
  id INTEGER
)")
```

Use backticks, which keep the newlines:

```wren
// Correct: the backtick literal keeps the newlines.
Db.migrate("init", `
  CREATE TABLE t (
    id INTEGER
  )
`)
```

The name of the migration is used to avoid repeating migrations. Use a
descriptive name.

You can have multiples queries separated by `;`. The split honours SQL syntax:
a `;` inside `'a;b'`, `"an;identifier"`, `[a;b]`, a `-- comment`, a
`/* block comment */` or a `CREATE TRIGGER ... BEGIN ...; ... END;` body does
not end a statement.

### Atomic migrations

Every `Db.migrate` call runs as one unit. The statements and the row in
`BIALET_MIGRATIONS` commit together, so a migration that fails leaves nothing
behind: no table, no half-copied column and no version row. Fix the SQL and
restart; the migration runs again from the start.

```wren
Db.migrate("Add note", `
  CREATE TABLE note (id INTEGER PRIMARY KEY, body TEXT);
  INSERT INTO note (body) VALUES ('first');
`)
```

Two workers starting at the same time serialize on the write lock, and the
second one finds the version row and does nothing. Each call is atomic on its
own, but the order in which two processes apply different migrations is not
guaranteed, so start multiple workers one at a time.

A migration that can only run outside a transaction takes `false` as the third
argument:

```wren
Db.migrate("Reclaim space", `VACUUM`, false)
Db.migrate("Rebuild note", `
  PRAGMA foreign_keys = OFF;
  CREATE TABLE note_new (id INTEGER PRIMARY KEY, body TEXT);
  INSERT INTO note_new SELECT id, body FROM note;
  DROP TABLE note;
  ALTER TABLE note_new RENAME TO note;
  PRAGMA foreign_keys = ON;
`, false)
```

That is the whole escape hatch. `VACUUM`, a change of `PRAGMA journal_mode` and
the `PRAGMA foreign_keys = OFF` table rebuild cannot run inside a transaction;
SQLite either rejects them or, for the foreign-key pragma, silently ignores the
change. With `false` the statements and the version row run one at a time, so a
failure leaves the statements that already ran applied and no version row.
Re-running after the fix repeats them. Accept that risk deliberately; prefer
`true` (the default) for everything else.

> ⚠️ Pitfall: a migration name is the dedup key, not a version you bump. Editing
> an already-applied migration does not re-run it and does not undo it. Write a
> new migration with a new name, or restore the backup.

The version row also stores a SHA-256 hash of the migration SQL. Editing an
applied migration logs:

```
Warning: migration 'Add note' changed after it was applied; the new SQL will not run.
```

The SQL does not run again: running an edited migration on a database that
already holds the first version's effects is unsafe. The hash covers the SQL
exactly as written, so whitespace and comment edits are detected too. A `Fn`
callback has no SQL text and stores no hash, so editing a callback is not
detected. Rows from older binaries have no hash; the next boot fills it in
without a warning.

A list applies each item as one statement, with no further split. Use it when a
statement legitimately contains `;` or when you want the statements kept apart:

```wren
Db.migrate("Seed config", [
  `INSERT INTO BIALET_CONFIG VALUES ('title', 'Bialet example page')`,
  `INSERT INTO BIALET_CONFIG VALUES ('perPage', '10')`
])
```

Use migration to insert non-transactional data. You can interact with the
`BIALET_*` tables.

```wren
Db.migrate("Add default title", `INSERT INTO BIALET_CONFIG VALUES ('title', 'Bialet example page')`)
```

## Bialet tables

Bialet tables are prefixed with `BIALET_`.

- `BIALET_CONFIG`: The configuration table.
- `BIALET_MIGRATIONS`: The migration history table.
- `BIALET_SESSION`: The session table.
- `BIALET_FILES`: The file storage table.
- `BIALET_LOGS`: The logging table. Each `System.print`/`System.log` line is
  stored (cut at 4096 bytes); rows older than 30 days are pruned, and the table
  keeps at most 100,000 rows.
- `BIALET_REMOTE_MODULES`: The remote module cache table.

If you delete or alter any of these tables your application will not work
correctly.

Every timestamp these tables store (`createdAt`, `updatedAt`) is UTC, and
Bialet's retention compares against UTC. `BIALET_TIMEZONE` does not change that:
it sets the zone of `Date`, the log line prefix and SQLite's `localtime`
modifier. See [Stored timestamps](datetime.md#stored-timestamps).

You may insert, update or delete rows, however do it with caution.
