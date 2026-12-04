# Wren Language Guide

Wren is a small object-oriented scripting language. See the full documentation
at [wren.io](https://wren.io).

Bialet embeds a heavily modified dialect of Wren. The syntax itself has been
extended — not through libraries, but directly in the parser — to support native
SQL queries and rich string interpolation:

- Native queries: ``var users = `SELECT * FROM users`.fetch`` compiles into a
  query execution call. See the [Database](database.md) guide.
- Template strings: `var output = <p>Hello {{ name }}</p>` is syntax that
  evaluates to a string with interpolation. See [Templates](template.md) for
  details.

This is a deliberate dialect, not standard Wren. Code written for stock Wren
will not necessarily run unchanged in Bialet, and the reverse is true. Treat the
Bialet dialect as its own thing.

## Quick Guide

```wren
// Variables
var name = "Alice"
var count = 42

// Classes and constructors
class User {
  construct new(data) { _data = data }
  name { _data["name"] }
}

// Methods return the last expression — no `return` needed
class Math {
  static square(n) { n * n }
  static foo {
    var x = 2
    return x         // only needed for early return
  }
}

// Functions and closures
var doubled = [1, 2, 3].map { |n| n * 2 }

// String interpolation
System.log("Hello %(name)!")

// Control flow
if (count > 10) { System.print("high") }
for (item in [1, 2, 3]) { System.print(item) }
for (i in 0...100) { System.print(i) }

// Conditions are expressions
var label = count > 10 ? "yes" : "no"

// Lists and Maps
var list = [1, 2, 3]
list.add(4)
var map = { "key": "value" }
map["name"] = "Bob"

// Filters and chains
var positives = [1, -2, 3].where { |n| n > 0 }
var names = users.map { |u| u.name }.join(", ")
```

## Why Wren?

Bialet could have embedded Lua, JavaScript, or Ruby. Wren was chosen for three
reasons.

**It is small and embeddable.** The VM is dependency-free C and links into the
same binary as the HTTP server and SQLite. There is no JavaScript engine to
ship, no runtime to install, and no second process to supervise.

**It is object-oriented all the way down.** Classes, methods, and closures are
the whole language. There are no primitives and no wrapper types: everything is
an object, `3` is a `Num`, and `(-3.5).type.name` is `Num`. One kind of thing
is what keeps the language small and predictable.

**It reads like the languages you already know.** Classes, `if`/`while`/`for`,
blocks, and string interpolation, with no type annotations and no build step.
If you have written JavaScript or Python, the [mapping table
below](#wren-for-javascript-and-python-developers) is most of what you need.

Bialet extends the syntax in two places: backtick strings run SQL, and `<...>`
blocks are HTML with `{{ }}` interpolation. Both are described below.

### What Wren costs you

The language is the biggest trade-off in Bialet, so it is worth stating plainly:

- **No package ecosystem.** Modules come from GitHub URLs, not a registry. See
  [External Modules](external-modules.md).
- **No LSP or autocomplete today.** The VS Code and Vim plugins provide syntax
  highlighting; an LSP is on the
  [roadmap](https://github.com/bialet/bialet/blob/main/ROADMAP.md). The language
  is small enough that this is livable, but it is not TypeScript.
- **A smaller talent pool.** Most developers have never written Wren. Budget a
  day to learn it, and expect to explain it to whoever maintains the app next.
- **The dialect is not stock Wren.** Code written for `wren.io` does not run
  unchanged; see [Bialet vs. Standard Wren](#bialet-vs-standard-wren).

If any of those is a dealbreaker, Bialet is the wrong tool. If they are
acceptable for a small app on one server, the language is pleasant and its
whole surface fits on this page.

### Why not Lua, JavaScript, or PHP?

Lua embeds just as easily and has a larger ecosystem, but its tables make
classes and HTML templating a build-your-own exercise. A JavaScript engine
brings a parser, a JIT, and a garbage collector that application code can
reach — a large attack surface for a server that is supposed to be one 3.7 MB
binary. PHP would mean deploying a runtime and a web server again, which is the
stack Bialet exists to remove. Wren was the smallest language with real class
syntax and a clean C embedding API.

### Wren for JavaScript and Python developers

| Concept        | JavaScript / Python        | Wren                                        |
| -------------- | -------------------------- | ------------------------------------------- |
| Variable       | `let x = 1` / `x = 1`      | `var x = 1`                                 |
| Function       | `(a) => a * 2` / `lambda`  | `Fn.new { \|a\| a * 2 }`                    |
| Class          | `class A {}`               | `class A { construct new() {} }`            |
| Method         | `foo(a) { }`               | `foo(a) { a * 2 }`                          |
| Field access   | `this.name` / `self.name`  | `_name` (implicit receiver)                 |
| Interpolation  | `` `${x}` `` / `f"{x}"`    | `"%(x)"`                                    |
| List           | `[1, 2, 3]`                | `[1, 2, 3]`                                 |
| Map            | `{}` / `dict`              | `{"key": "value"}`                          |
| Loop           | `for (x of xs)`            | `for (x in xs)`                             |
| Ternary        | `a ? b : c`                | `a ? b : c`                                 |
| Missing value  | `undefined` / `None`       | `null` (there is no `undefined`)            |
| Equality       | `===`                      | `==` (value equality; no `===`)             |

Two Wren differences surprise people most. Only `false` and `null` are false —
`0` and `""` are true. And a method returns its last expression, so `return` is
only needed for an early exit. Both are covered in the [Quick
Guide](#quick-guide) above.

## Try Wren Online

The upstream language has an interactive playground where you can experiment
with Wren syntax outside of Bialet:

**[wren.io/try/](https://wren.io/try/)**

## Values and Types

Wren has a small, predictable set of built-in types.

### Booleans

```wren
true
false
```

> ⚠️ Pitfall: `null` is false; everything else (including `0` and `""`) is true.

### Numbers

```wren
var a = 42
var b = 3.14
var c = 0xff      // hex literal
```

All numbers are 64-bit floats (IEEE 754). Arithmetic: `+`, `-`, `*`, `/`, `%`,
plus bitwise `&`, `|`, `^`, `~`, `<<`, `>>`.

Convert strings to numbers with `Num.fromString()` — essential in Bialet since
database values come back as strings:

```wren
var votes = Num.fromString(row["votes"])
```

### Strings

```wren
var s = "hello"
var t = s + " world"   // "hello world"
```

Strings are immutable. `.count` is the number of **code points**, not bytes:
`"Arpón".count` is `5`. Indexing, `indexOf`, and ranges use **byte offsets**, so
`"Arpón"[0..4]` is not the whole string. `.bytes.count` gives the byte length
(`"Arpón".bytes.count` is `6`), and `.codePoints` gives the code points.

> ⚠️ Pitfall: mixing `.count` with byte offsets truncates accented text.
> `line[0..line.count - 1]` drops the last byte of every multi-byte character.
> Split on a delimiter (`line.split(":")`) instead of slicing by index, or use
> `.codePoints` / `.bytes.count` when you really need character or byte
> arithmetic.

> ⚠️ Pitfall: strings don't implement `<`, `>`, `<=`, or `>=` —
> `"a" < "b"` raises `String does not implement '<(_)'.`. Only `==` and
> `!=` work directly. To sort or compare strings by value (e.g.
> `"YYYY-MM-DD"` dates as text), convert to a comparable number first —
> for dates, a Julian day number; for single characters, `.codePoints`
> gives you comparable `Num`s you can rebuild with
> `String.fromCodePoint(n)`.

### Null

```wren
var val = null
```

Bialet makes `null` forgiving in templates: a small set of methods never throws,
so missing data renders as empty output instead of crashing the request. On
`null`:

- `null["key"]` returns `null`
- `null.count` returns `0`
- `null.map { ... }` returns an empty list
- `null.to(Class)` returns `null`
- `null.toString` returns `""`
- `null.toNum` returns `0`
- `null.toBool` returns `false`

Any other method call on `null` still throws — `Null does not implement 'x'.`
For example `null.get("key")` is a runtime error. Use the safe methods above, or
a `|| default` fallback, in templates. The default form is on `Map`:
`map.get("key", fallback)`, not on a null value.

### Lists

```wren
var list = [1, 2, 3, 4]
list.add(5)
list[0]       // 1
list.count    // 5
```

### Maps

```wren
var map = { "name": "Alice", "age": "30" }
map["name"]                     // "Alice"
map.containsKey("email")        // false
map.get("email")                // null
map.get("email", "none")        // "none"
```

`map.get(key)` is the same as `map[key]`; `map.get(key, default)` returns the
default only when the key is missing, so a stored `null` still comes back as
`null`.

### Ranges

```wren
1..5      // inclusive: 1, 2, 3, 4, 5
1...5     // exclusive: 1, 2, 3, 4
```

## Variables and Blocks

```wren
var x = 10
var y = x + 1
```

Variables are block-scoped. A block is delimited by `{ }`:

```wren
{
  var inside = "visible here"
}
// System.print(inside) — ERROR, not accessible
```

Closures capture variables from enclosing scopes:

```wren
var counter = 0
var increment = Fn.new { counter = counter + 1 }
increment.call()
System.print(counter)   // 1
```

## Control Flow

### If / Else

```wren
if (score > 10) {
  System.print("high")
} else if (score > 5) {
  System.print("medium")
} else {
  System.print("low")
}
```

### While

```wren
var i = 0
while (i < 5) {
  System.print(i)
  i = i + 1
}
```

### For

Wren's `for` iterates over any sequence — lists, maps, ranges, strings:

```wren
for (item in [1, 2, 3]) {
  System.print(item)
}

for (i in 0...100) {
  System.print(i)   // 0 through 99
}
```

### Ternary (Conditional)

Wren doesn't have `?:` as a dedicated operator. But `if`/`else` is an expression
— the condition with a `?` prefix:

```wren
var label = totalVotes > 0 ? "active" : "empty"
```

### Break and Continue

```wren
for (item in list) {
  if (item == null) continue
  if (item == "stop") break
  System.print(item)
}
```

No `break` with a label, no `switch`/`case`.

## Functions

Functions are first-class values created with `Fn.new`:

```wren
var add = Fn.new { |a, b| a + b }
add.call(3, 4)   // 7
```

The parameter list uses pipe syntax: `|a, b|`.

### Closures as Blocks

Wren has a sugary shorthand for closures passed as the last argument to a method
— called a _block argument_:

```wren
[1, 2, 3].map { |n| n * 2 }          // [2, 4, 6]

items.where { |item| item != null }   // filter in place
```

Use `_` for the argument name when you don't need it:

```wren
items.where { |_| true }
```

This is the same `Fn` you'd create with `Fn.new` — just more readable when
chaining.

## Classes

```wren
class Animal {
  construct new(name) {
    _name = name
  }

  name { _name }
  name=(n) { _name = n }

  speak { "(silence)" }
}

class Dog is Animal {
  construct new(name, breed) {
    super(name)
    _breed = breed
  }

  speak { "Woof!" }
}
```

Wren is single-inheritance. Use `super(...)` to call the parent constructor and
`super.method()` to call overridden methods.

### Getters and Setters

Methods with zero arguments that are accessed without `()` are getters:

```wren
var d = Dog.new("Rex", "Labrador")
d.name          // getter, returns "Rex"
d.name = "Max"  // setter
```

Bialet adds one rule for methods: `obj.name` falls back to calling a
zero-argument method `name()` when the class has no getter `name`. So
`" x ".trim` and `list.clear` work as well as their parenthesized forms.
`obj.name()` always calls the method. A class cannot declare both a getter
`name` and a zero-argument method `name()`: the compiler rejects the second
declaration, because `obj.name` would be ambiguous. The fallback is one-way:
`count()` does not read the `count` getter.

### Static Methods

```wren
class MathUtil {
  static square(n) { n * n }
}
MathUtil.square(5)   // 25
```

### Privacy Convention

Wren has no `private` keyword. Prefix field and method names with an underscore
to signal they're internal:

```wren
class Poll {
  votes_(opt) { Num.fromString(opt["votes"]) }
}
```

### The `is` Operator

Check if an object is an instance of a class:

```wren
var d = Dog.new("Rex", "Labrador")
d is Dog       // true
d is Animal    // true
d is String    // false
```

## Single-Expression Blocks

This is Wren's most distinctive feature and the one that makes Bialet code
unusually compact.

A block (method body or class body) that ends with an expression returns that
expression automatically — no `return` keyword needed:

```wren
class Poll {
  construct new() {
    _opts = null
  }

  // Single-expression getter: caches and returns query results
  options { _opts || (_opts = `SELECT * FROM poll`.fetch) }

  // Multi-statement method: performs a side effect (UPDATE), clears cache.
  // Last expression (_opts = null) evaluates to null — no return needed.
  vote(opt) {
    `UPDATE poll SET votes = votes + 1 WHERE id = ?`.query(opt)
    _opts = null
  }

  // Reduce over cached options — reads like a description, not plumbing
  totalVotes { options.reduce(0) { |sum, opt| sum + votes_(opt) } }

  // Ternary in a single expression
  percentage(opt) { totalVotes > 0 ? ((votes_(opt) / totalVotes) * 100).round : 0 }

  votes_(opt) { Num.fromString(opt["votes"]) }
}
```

This is a complete domain class. No ORM, no annotations, no configuration — just
Wren methods that express the logic directly.

### Same line vs. next line

The implicit return applies when the expression starts on the same line as the
opening `{`, or when the body starts with an HTML literal on the next line:
HTML is never a statement, so it is the body's value. Any other body that
starts on a following line is a statement body — each statement runs, the last
value is discarded, and the method returns `null`:

```wren
class Shape {
  // Expression body — starts on the `{` line, the value is returned
  area(w, h) { w * h }

  // Same for HTML — may also start on the next line
  badge(label) { <span class="badge">{{ label }}</span> }

  // Expression moved to the next line — computes then discards, returns null
  brokenArea(w, h) {
    w * h
  }

  // Statement body — runs the query, returns null unless you `return`
  increment(id) {
    `UPDATE votes SET n = n + 1 WHERE id = ?`.query(id)
  }
}
```

`brokenArea(2, 3)` evaluates `2 * 3` and throws the result away, returning
`null`. In a template this renders as empty output; a block doing the same
inside `{{ }}` now warns at compile time, while a method body stays silent.
Keep code on the same line as `{` when you want the implicit return, use an
HTML body on the next line when the body is markup, and use an explicit
`return` for any multi-line method that must return a value.

> ⚠️ Pitfall: this rule applies to block arguments (`.map { }`, `.where { }`,
> `Fn.new { }`, ...) exactly the same way, and it's easy to miss because the
> block silently returns `null` for every call. Inside `{{ }}` the compiler
> now warns once per file; `Fn.new`, Cron and migration bodies stay silent:
> ```wren
> // Bug: filters out everything. `libre` never gets returned because it's
> // not on the same line as `{`, so the block's value is null every time.
> list.where { |x|
>   var libre = true
>   if (x == 2) libre = false
>   libre
> }.toList  // -> []
>
> // Fixed: explicit return
> list.where { |x|
>   var libre = true
>   if (x == 2) libre = false
>   return libre
> }.toList  // -> the actual filtered list
> ```
> A single-expression block (`{ |x| x * 2 }`) is unaffected — implicit
> return always works there, and equally when the body is an HTML literal on
> the next line.

### When You Need `return`

For multiline methods that branch early, use explicit `return`:

```wren
static footer {
  if (requestHasVoted) {
    return <footer>You voted. Thanks!</footer>
  }
  return <footer>Cast your vote above.</footer>
}
```

Bialet's template system leans on this: a template function is typically a
single-expression method whose body is an HTML string block — no `return`
clutter.

## String Interpolation

Use `%(expr)` anywhere in a string:

```wren
var name = "Alice"
"Hello, %(name)!"   // "Hello, Alice!"

var total = 42
System.log("Found %(total) results")
```

Any expression works, not just variables:

```wren
"Users online: %(onlineUsers.count - idleUsers.count)"

"<a href='/user/%(user["id"])'>%(user["name"])</a>"
```

### Templates: HTML String Blocks

String interpolation is the foundation of Bialet's template syntax. When you
write:

```html
<main>
  <h1>{{ title }}</h1>
  <ul>
    {{ items.map { |item|
    <li>{{ item }}</li>
    } }}
  </ul>
</main>
```

The `<main>...</main>` is a string expression — Bialet transforms HTML inline
blocks into string literals with `%(...)` interpolation. `{{ }}` is syntactic
sugar for `%(...)` inside HTML blocks.

The result is a seamless flow between HTML markup and Wren logic. Iterate over
database rows and emit `<li>` tags without context-switching to a separate
template language. See the [Templates](template.md) guide for the full template
system including layout patterns, partials, and the `_app.wren` convention.

## Collections and Sequences

`Sequence` is the parent class of all iterable types (List, Map, Range, String).
It provides a rich set of higher-order methods:

### Transform

```wren
[1, 2, 3].map { |n| n * n }           // [1, 4, 9]
```

### Filter

```wren
[1, null, 3].where { |n| n != null }  // [1, 3]
```

### Reduce

```wren
[1, 2, 3].reduce(0) { |sum, n| sum + n }  // 6
```

### Test

```wren
[1, 2, 3].any { |n| n > 2 }   // true
[1, 2, 3].all { |n| n > 0 }   // true
items.contains("target")        // true/false
```

### Accumulate

```wren
[1, 2, 3].join(", ")           // "1, 2, 3"
[1, 2, 3].count                // 3
items.isEmpty                   // true/false (zero elements)
name.isBlank                    // true for null, "", "   " and empty sequences
name.isFilled                   // the exact inverse of isBlank
```

### Paginate

```wren
[1, 2, 3, 4, 5].take(2)        // [1, 2]
[1, 2, 3, 4, 5].skip(2)        // [3, 4, 5]
```

### Materialize

```wren
(1..5).toList                    // [1, 2, 3, 4, 5]
```

### Bialet Extensions

Bialet adds a few convenience methods:

```wren
[1, 2, 3].first                  // 1 (null for empty lists)
"<script>".safe                   // "&lt;script&gt;" (HTML escape, pre-escape)
"<b>x</b>".raw                    // HtmlNode (mark as safe HTML)
"hello".upper                     // "HELLO"
"HELLO".lower                     // "hello"
"42".toNum                        // 42 (as Number)
"1".toBool                        // true
list.to(User)                     // map list of Maps into User instances
value.isBlank                     // null, "", "   " and empty sequences
value.isFilled                    // the exact inverse
```

`isBlank` and `isFilled` are getters on every object and follow the form
semantics: `null`, whitespace-only strings and empty sequences (list, map,
range) are blank, while `false` and `0` are values and are not. `isEmpty` stays
the zero-elements check: `"   ".isEmpty` is `false` but `"   ".isBlank` is
`true`. Guard a missing `Request.post` result with `if (value.isBlank)` instead
of `if (!value)` — the latter also matches `false` and misses `"   "`.

The `.to(Class)` method on Sequence and Map is especially useful with database
results:

```wren
var posts = `SELECT * FROM posts`.fetch.to(Post)
var post  = `SELECT * FROM posts WHERE id = ?`.first(1).to(Post)
```

## Imports

```wren
import "shared" for Shared
import "math" for Math, PI
import "liquids" for Water
import "beverages" for Coffee, Water as H2O, Tea
```

Use `as` to import a variable under a different name:

```wren
import "beverages" for Water as H2O
// var water = H2O.new()
```

Module paths are relative to the importing file. In Bialet you can also import
from GitHub:

```wren
import "gh:user/repo/module" for ClassName
```

See [External Modules](external-modules.md) for details on external
imports, and the [advanced routing guide](advanced-routing.md) for
file-based module resolution.

### The `random` module

`random` is built into the binary. Import it explicitly:

```wren
import "random" for Random

var rng = Random.new()          // seeded from the OS CSPRNG
var dice = rng.int(1, 7)        // 1 to 6
var coin = rng.sample(["heads", "tails"])
```

`Random.new()` takes its seed from the operating system CSPRNG (`/dev/urandom`
on POSIX, `rand_s` on Windows), so two generators created in the same second no
longer hold the same state. If that source cannot be read, the constructor
aborts; it does not fall back to the clock.

Only the seeding is cryptographic. The generator is WELL512a, a fast
non-cryptographic PRNG whose output is predictable from observed values, so do
not use `Random` for tokens, OTPs, password-reset codes, session identifiers or
nonces. `Util.randomString` is the CSPRNG-backed choice for those.

`Random.new(seed)` takes a `Num` seed, or a sequence of up to 16 numbers, and is
reproducible: the same seed and calls give the same values. Use it for tests,
replays and seeded dice rolls. Methods:

| Method | Result |
|---|---|
| `float()` | a number in `[0, 1)` |
| `float(end)` | a number in `[0, end)` |
| `float(start, end)` | a number in `[start, end)` |
| `int()` | a non-negative whole number |
| `int(end)` | a whole number in `[0, end)` |
| `int(start, end)` | a whole number in `[start, end)` |
| `sample(list)` | one random element |
| `sample(list, count)` | `count` distinct random elements |
| `shuffle(list)` | shuffles `list` in place |

> ⚠️ Pitfall: `int(end)` excludes `end`. A six-sided die is
> `rng.int(1, 7)`, not `rng.int(1, 6)`.

## Bialet vs. Standard Wren

Bialet uses a modified Wren VM with additions for web development. Here's what
differs from upstream Wren.

### No Concurrency

Bialet is single-threaded per request. Each HTTP request gets a fresh Wren VM —
created when the request arrives, destroyed after the response is sent. There is
no shared state between requests (use [SQLite](database.md) or
[Session](reference.md) for persistence).

Wren's cooperative multitasking features (`Fiber`) depend on VMs persisting
across yield points. Since Bialet tears down the VM after every request, the
concurrency model doesn't apply.

### Fiber Is Not Tested

The `Fiber` class exists in the embedded VM and `Fiber.abort()` is used
internally for error signaling. However, `Fiber.yield()`, `Fiber.call()`,
`Fiber.transfer()`, and all cooperative multitasking features are **untested and
unsupported** in Bialet.

Do not rely on Fibers for application logic. Use the database or session store
when you need to persist state across request cycles.

### `Fiber.try()` for Contained Failure

While cooperative multitasking (`yield`/`call`/`transfer`) is unsupported,
`Fiber.new { ... }.try()` works well for a different, common purpose:
containing a call that might throw so it can't take the whole request down.
This is the idiomatic way to call an external service (or any risky code)
as best-effort, degrading gracefully instead of failing the page:

```wren
var fiber = Fiber.new {
  return Http.get("https://flaky-service.example.com/status")
}
var value = fiber.try()
if (fiber.error) {
  // fiber.error holds the error message (a String); log it and degrade
  System.log("Best-effort call failed: %(fiber.error)")
} else {
  // use value
}
```

`fiber.try()` never propagates the exception to the caller — `fiber.error`
is set (non-`null`) when the block raised one, and stays `null` otherwise.
`Http.get`/`post`/`put`/`delete` already do this internally (see
[HTTP Calls](http-calls.md)), so you only need this pattern yourself for
other code paths that can throw — a third-party import, `Json.parse` on
untrusted input, or your own domain logic.

### Bialet-Specific Classes

Bialet adds these classes on top of standard Wren:

| Class      | Purpose                                                                                   |
| ---------- | ----------------------------------------------------------------------------------------- |
| `Query`    | Backtick SQL: `` `SELECT * FROM users`.fetch `` — see [Database](database.md)             |
| `Request`  | Incoming HTTP request (method, URI, headers, body, files) — see [Reference](reference.md) |
| `Response` | Outgoing HTTP response (status, headers, body, redirect) — see [Reference](reference.md)  |
| `Cookie`   | Parse, set, and delete cookies — see [Reference](reference.md)                            |
| `Session`  | Server-side session storage with CSRF protection — see [Reference](reference.md)          |
| `Db`       | Database migrations and ORM-like save/delete — see [Reference](reference.md)              |
| `Http`     | Outbound HTTP requests (GET/POST/PUT/DELETE) — see [HTTP Calls](http-calls.md)            |
| `Date`     | Date and time with formatting, arithmetic, and timezones — see [Reference](reference.md)  |
| `File`     | File uploads stored in SQLite — see [Reference](reference.md)                             |
| `Markdown` | Render Markdown, list Markdown files and read front matter — see [Reference](reference.md) |
| `Json`     | JSON parse and stringify — see [Reference](reference.md)                                  |
| `Config`   | Key-value configuration store — see [Reference](reference.md)                             |
| `Cron`     | Scheduled tasks — see [Reference](reference.md)                                           |
| `System`   | Logging and stdout output — see [Reference](reference.md)                                 |
| `Util`     | Helpers: hashing, encoding, random strings, URL encoding — see [Reference](reference.md)  |

The full API reference with method signatures and examples is on the
[Reference](reference.md) page.
