# Common Pitfalls

These are the traps that bite hardest when you build Bialet apps. Each one was
reproduced against a running app. Quoted error messages are the text Bialet
actually prints.

Most are Wren rules rather than Bialet rules. They only become obvious once a
page that worked on an empty database meets its first row.

## 1. `toString` is a getter; `trim` is a method

```wren
name=(val) { _name = val.toString.trim() }    // canonical
// name=(val) { _name = val.toString.trim }    // also works: trim() takes no arguments
```

`toString`, `count`, `keys` and `values` are getters, so they take no
parentheses. `trim` is a **method**, and its canonical spelling keeps the `()`.
Bialet also accepts a no-paren call when the class has no getter of that name.
`obj.name` falls back to a zero-argument `name()`. That is why `" x ".trim`,
`list.clear` and `Klass.new` run without parentheses. `toString()` remains an
alias for the getter.

The fallback only goes one way. `count()` does not return the `count` getter. A
class also cannot declare both a getter and a zero-argument method with the same
name. The compiler rejects the second declaration, because the no-paren spelling
would be ambiguous. Keep the `()` where the call matters, especially for a side
effect such as `list.clear`. Without them, a reader cannot tell a field from a
call.

A `get name { ... }` declaration is not Wren either. That habit comes from Java,
C# or PHP. The compiler reports:

```
Wren has no 'get' declaration. Write the getter as 'name { ... }' or the
method as 'name() { ... }'.
```

`set name { ... }` gets the matching hint with the setter form
`name=(value) { ... }`. A member literally named `get` or `set` is fine.
`get { ... }` is an ordinary getter and `get(x) { ... }` is a method.

## 2. Every method that produces a value needs an explicit `return`

Wren is not expression-oriented. A method returns the value of `return`, not the
last expression.

```wren
static forDay(day) {
  return `SELECT * FROM orders WHERE deliveryDate = ?`.fetch(day).to(Order)
}
```

A missing `return` yields `null`. The caller then does `for (row in null)`, which
raises a catchable `Value is not iterable.` error and turns the request into a
500. Check the result first with `if (!rows) rows = []` to avoid the failed
request.

## 3. `BIALET_CONFIG` stores `(key, val)`, not `(key, value)`

```wren
Config.set("fee_amount", "20000")   // correct
// INSERT INTO BIALET_CONFIG (key, value) ...
// Query Error: table BIALET_CONFIG has no column named value
```

Use `Config.set/get/bool/num/enable/disable/json` (see
[Configuration](configuration.md)). Never hand-write the table.

## 4. Query methods take at most seven positional arguments

```wren
`SELECT * FROM x WHERE a=? AND b=? AND c=? AND d=? AND e=? AND f=? AND g=? AND h=?`
  .fetch([a, b, c, d, e, f, g, h])
// .fetch(a, b, c, d, e, f, g, h) -> Query does not implement 'fetch(_,_,_,_,_,_,_,_)'
```

The same limit applies to `.first`, `.val`, `.toNum`, `.toBool`, `.query` and
`.order`. Put eight or more values in one List.

## 5. Every file imports what it uses

```wren
// route file
import "/_app/template" for Layout
import "/_app/domain" for Item, Member

// _app/template.wren that calls Periods
import "/_app/domain" for Periods
```

A template is a separate module, so it does not inherit the route's imports.
That is why `{{ Periods.label(...) }}` can fail with `Variable is used but not
defined` even though `Periods` exists in `_app/domain.wren`.

## 6. `_tests/_init.wren` variables are global to every test file

```wren
// _tests/_init.wren
var day = "2026-05-04"

// _tests/flujo.wren
// var day = "2026-05-04"   // Module variable is already defined: day
```

Use the variable from `_init.wren`, give the local one another name, or wrap the
shared data in a function. `Test` is also preloaded, so never
`import "bialet/test" for Test`.

## 7. Tests use a temporary database; manual HTTP does not

`bialet -T` runs against a temporary database, so test rows do not pollute
`_db.sqlite3`. Manual `curl` POSTs against a running server **do** write to
`_db.sqlite3`. When you verify by hand, delete the rows you inserted, or back up
and restore the file.

## 8. `Date.new(number)` is epoch **seconds**, not a year

`Date.new(1792292400)` builds the instant 1792292400 seconds after 1970,
formatted in `Date.tz`. Pass a zone as the second argument:
`Date.new(1792292400, "UTC")`. `Date.fromUnix(seconds)` gives the same value and
also takes a zone.

`+` and `-` with a number shift the instant by **seconds**. Subtracting one
`Date` from another returns the seconds between them, the same as `.diff`.
Adding two dates (`d1 + d2`) is refused. To move **calendar days** without
changing the wall clock, use `addDays(n)`. That covers month ends, leap days,
and DST.

```wren
Date.new(2024, 2, 28).addDays(1)               // 2024-02-29 00:00:00
Date.new(2024, 1, 1, 9, 0, 0).addDays(-1)      // 2023-12-31 09:00:00
```

For "now" use `Date.new()`.

## 9. `Num.fromString` does not understand `1.234,50`

It returns null for thousands separators and decimal commas. Normalize first
(see `Money.parse` in [Recipes](recipes.md)), or store integer cents and parse
the form value with the helper.

## 10. Inner HTML tags are not checked for balance

The parser tracks the outermost tag name and ends the string at the close tag
that matches it. Tags with a *different* name inside are never validated. An
unclosed inner tag is served verbatim, and only the browser repairs it:

```wren
var served = <div><span>Hello</div>
// the browser closes the <span>
```

Same-tag nesting is fine (`<div><div>Hello</div></div>`). Every copy of the
outermost tag must still be closed. A missing close tag or one extra close tag
is a compile error. A close tag with a different name is not validated, so it
only fails when it leaves the outermost tag one close short. See
[Template](template.md) for the nesting rules.

## 11. Assigning a property needs an explicit setter

```wren
class Wine {
  id { _id }
  id=(value) { _id = value }   // without this line `wine.id = x` fails
}
```

Wren does not synthesize setters. `Wine does not implement 'id=(_)'` means the
getter exists but the setter does not. The constructor writing `_id` is not a
public setter.

## 12. Do not put a Query inside `%(...)` or `{{ }}`

```wren
// wrong: Query is not allowed inside handlebars or interpolated expressions
System.log("rows: %(`SELECT COUNT(*) FROM loans`.toNum)")

// correct
var count = `SELECT COUNT(*) FROM loans`.toNum
System.log("rows: %(count)")
```

This bites hardest in `_tests/_init.wren`, where the whole suite then fails
before the app is exercised.

## 13. Zero-argument methods work with or without `()`

```wren
class Klass {
  static total() { 42 }
}
Klass.total()   // 42
Klass.total     // 42: no getter total, so the VM calls total()
```

A no-paren access first looks for a getter `name`. When the class has none, it
calls a zero-argument method `name()`. Declaring both a getter `name` and a
zero-argument method `name()` in one class is a compile error, because the
no-paren spelling would be ambiguous. The fallback is one-way: `count()` is an
error, not the `count` getter. Constructor calls like `Klass.new` and
side-effecting methods like `list.clear` therefore run without parentheses. Keep
`()` where the reader should see that the access is a call.

## 14. `_init.wren` runs once; do not collide with UNIQUE keys

A test that inserts the same unique value as `_tests/_init.wren` fails before it
exercises anything. Use `INSERT OR IGNORE`, or seed distinct values per file.

## 15. HTML templates use `{{ }}`, not `%(...)`

```wren
// correct in a route/template HTML block
<p>Total: $ {{ Money.fmt(total) }}</p>

// wrong: %(...) is Wren string interpolation, and HTML renders it literally
<p>Total: $ %(Money.fmt(total))</p>
```

`%(...)` only works inside a Wren string literal. In an HTML block Bialet uses
`{{ expression }}`. See [Template](template.md).

## 16. Name the columns in every INSERT

```wren
// breaks as soon as the table has an id/createdAt column:
`INSERT INTO expenses VALUES (?, ?, ?)`
// correct:
`INSERT INTO expenses (concept, cents, spentOn) VALUES (?, ?, ?)`
```

`expenses has 7 columns but 6 values supplied` is this mistake. Naming the
columns also keeps the insert valid when a later migration adds a column.

## 17. The form `name` must match `Request.post` exactly

```wren
<input name="dia" type="date">
var day = Request.post("day")   // null: the key is "dia"
```

A mismatch silently yields null. The POST returns 302 but nothing is saved, or
the handler crashes formatting null. Keep the HTML `name` and the
`Request.post`/`Request.get` key identical, or use the same constant.

## 18. Strings do not implement `<` or `>`

```wren
"2026-01-01" < "2026-02-01"
// Runtime Error: String does not implement '<(_)'.
```

Strings only support `==` and `!=`. Compare parsed values instead:

```wren
Date.new("2026-01-01") < Date.new("2026-02-01")
Num.fromString(a) < Num.fromString(b)
```

This is the classic "the list works until the first row exists" 500.

## 19. `{{ }}` must sit inside an HTML tag

`{{ }}` is interpolation **inside an HTML literal** only. It is not a general
template delimiter. A standalone `{{ aviso }}` is Wren map or block syntax, not
output, and fails with `Expect '}' after map entries`:

```wren
// wrong: no enclosing tag
return {{ count > 0 && <div class="box">...</div> }}

// correct: interpolate inside an element
return <main>{{ count > 0 && <div class="box">...</div> }}</main>
```

Once the expression is inside a tag, an HTML block works as an operand. If it
gets long, assign it to a variable above the template and interpolate that
inside a tag.

## 20. `""` is truthy in Wren

```wren
var name = Request.post("name", "")
if (!name) { ... }          // never true for ""
if (name.isBlank) { ... }   // true for null, "" and "   "
if (name.trim().count == 0) { ... }   // the same check without isBlank
```

Only `null` and `false` are falsy, so `!text` misses `""` and whitespace.
`text.isBlank` is the form-oriented check. It is true for `null`, a
whitespace-only string and an empty sequence, and false for `false` and `0`.
`isFilled` is its exact inverse. `text.isEmpty` only means zero elements, so
`"   ".isEmpty` is `false`.

## 21. Enforce rules in the domain, not only in the UI

Disabling a button is not validation, because a direct `POST` bypasses it. Put
the rule in the domain method, and add a UNIQUE index where the database can
express it. Example: "one open loan per book" must be checked in `Loan.create`,
not only by rendering the button as disabled.

## 22. Stored timestamps are UTC, `Date` is not

`CURRENT_TIMESTAMP`, `date('now')` and every framework `createdAt`/`updatedAt`
are UTC. `BIALET_TIMEZONE` changes `Date`, the log line prefix and SQLite's
`localtime` modifier. It does not change what is stored. Convert on read with
`datetime(createdAt, 'localtime')`, or with
`Date.fromUnix(Date.new(createdAt, "UTC").unix)`. Do not store `Date.now`
expecting UTC. It writes the app zone's wall clock with no offset. Store
`Date.now.unix` when you need an unambiguous instant.
`Date.new(createdAt, "UTC").unix` is the epoch seconds of a stored string, and
`Date.new(seconds, "UTC")` reads them back. `+`, `-` and `addDays` return a
`Date` in the app zone, so storing the result still writes a wall clock with no
offset. Store `.unix` when the value must be an instant.

## 23. A code body on the line after `{` returns `null`

A block body that starts with an HTML literal may begin on the next line. HTML
is never a statement, so it is the value:

```wren
{{ items.map { |item|
  <li>{{ item }}</li>
} }}
```

A body that starts with code on the next line is a statement list. Its value is
discarded, so the block returns `null` and the list renders empty. Inside `{{ }}`
the compiler warns once per file. A method body, `Fn.new` and Cron jobs stay
silent. Keep code on the `{` line:

```wren
// Wrong: the value of `item.name` is discarded
{{ items.map { |item|
  item.name
} }}

// Right
{{ items.map { |item| item.name } }}
```
