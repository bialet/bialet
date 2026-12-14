class Bool {
  [key] { null }
  map(f) { List.new() }
  count { 0 }
  safe { toString.safe }
}
class Fiber { safe { toString.safe } }
class Fn { safe { toString.safe } }
class Num { safe { toString.safe } }

// Null is widely used in Bialet in the templates.
// This way allow calling methods on null like a List or a Map
// and don't crash the program.
class Null {
  [key] { null }
  map(f) { List.new() }
  count { 0 }
  // Numeric/boolean conversions of absent data: 0 and false, so arithmetic and
  // `if (val)` work without a separate null check.
  toNum { 0 }
  toBool { false }
  // null is absent, so it is blank. isFilled is the exact inverse everywhere.
  isBlank { true }
  isFilled { false }
  to(Class) { this }
  safe { toString.safe }
}

class Sequence {
  all(f) {
    var result = true
    for (element in this) {
      result = f.call(element)
      if (!result) return result
    }
    return result
  }

  any(f) {
    var result = false
    for (element in this) {
      result = f.call(element)
      if (result) return result
    }
    return result
  }

  contains(element) {
    for (item in this) {
      if (element == item) return true
    }
    return false
  }

  count {
    var result = 0
    for (element in this) {
      result = result + 1
    }
    return result
  }

  count(f) {
    var result = 0
    for (element in this) {
      if (f.call(element)) result = result + 1
    }
    return result
  }

  each(f) {
    for (element in this) {
      f.call(element)
    }
  }

  isEmpty { iterate(null) ? false : true }

  // Form-oriented blankness: no elements at all. isBlank(false) must be false
  // and isBlank([0]) must be false, so the Object default (false/true) covers
  // scalars and this only refines an empty sequence. isEmpty stays the
  // zero-elements check; isBlank is the one that treats whitespace strings
  // (see String) and null as absent.
  isBlank { count == 0 }
  isFilled { count > 0 }

  map(transformation) { MapSequence.new(this, transformation) }
  to(Class) { map{ |element| Class.new(element) } }

  skip(count) {
    if (!(count is Num) || !count.isInteger || count < 0) {
      Fiber.abort("Count must be a non-negative integer.")
    }

    return SkipSequence.new(this, count)
  }

  take(count) {
    if (!(count is Num) || !count.isInteger || count < 0) {
      Fiber.abort("Count must be a non-negative integer.")
    }

    return TakeSequence.new(this, count)
  }

  where(predicate) { WhereSequence.new(this, predicate) }

  reduce(acc, f) {
    for (element in this) {
      acc = f.call(acc, element)
    }
    return acc
  }

  reduce(f) {
    var iter = iterate(null)
    if (!iter) Fiber.abort("Can't reduce an empty sequence.")

    // Seed with the first element.
    var result = iteratorValue(iter)
    while (iter = iterate(iter)) {
      result = f.call(result, iteratorValue(iter))
    }

    return result
  }

  join() { join("") }

  join(sep) {
    if (!(sep is String)) Fiber.abort("Separator must be a string.")
    var strings = []
    for (element in this) {
      strings.add(element.toString)
    }
    return strings.joinNative(sep)
  }

  joinInt_() {
    var strings = []
    for (element in this) {
      if (element.type != Bool || element) strings.add(element.toString)
    }
    return strings.joinNative("")
  }

  slice(start) { slice(start, -1) }
  slice(start, end) {
    var list = toList
    if (end < 0) {
      end = list.count
    }
    var result = []
    for (index in start...end) {
      result.add(list[index])
    }
    return result
  }

  toList {
    var result = List.new()
    for (element in this) {
      result.add(element)
    }
    return result
  }

  safe { toString.safe }
}

class MapSequence is Sequence {
  construct new(sequence, fn) {
    _sequence = sequence
    _fn = fn
  }

  iterate(iterator) { _sequence.iterate(iterator) }
  iteratorValue(iterator) { _fn.call(_sequence.iteratorValue(iterator)) }
  safe { join("") }
  toString { join("") }
}

class SkipSequence is Sequence {
  construct new(sequence, count) {
    _sequence = sequence
    _count = count
  }

  iterate(iterator) {
    if (iterator) {
      return _sequence.iterate(iterator)
    } else {
      iterator = _sequence.iterate(iterator)
      var count = _count
      while (count > 0 && iterator) {
        iterator = _sequence.iterate(iterator)
        count = count - 1
      }
      return iterator
    }
  }

  iteratorValue(iterator) { _sequence.iteratorValue(iterator) }
}

class TakeSequence is Sequence {
  construct new(sequence, count) {
    _sequence = sequence
    _count = count
  }

  iterate(iterator) {
    if (!iterator) _taken = 1 else _taken = _taken + 1
    return _taken > _count ? null : _sequence.iterate(iterator)
  }

  iteratorValue(iterator) { _sequence.iteratorValue(iterator) }
}

class WhereSequence is Sequence {
  construct new(sequence, fn) {
    _sequence = sequence
    _fn = fn
  }

  iterate(iterator) {
    while (iterator = _sequence.iterate(iterator)) {
      if (_fn.call(_sequence.iteratorValue(iterator))) break
    }
    return iterator
  }

  iteratorValue(iterator) { _sequence.iteratorValue(iterator) }
}

class String is Sequence {
  bytes { StringByteSequence.new(this) }
  codePoints { StringCodePointSequence.new(this) }

  // A whitespace-only string is blank, so a form field left as spaces counts
  // as empty; "0" and "false" are text, so they are filled.
  isBlank { trim().count == 0 }
  isFilled { trim().count > 0 }

  split(delimiter) {
    if (!(delimiter is String) || delimiter.isEmpty) {
      Fiber.abort("Delimiter must be a non-empty string.")
    }

    var result = []

    var last = 0
    var index = 0

    var delimSize = delimiter.byteCount_
    var size = byteCount_

    while (last < size && (index = indexOf(delimiter, last)) != -1) {
      result.add(this[last...index])
      last = index + delimSize
    }

    if (last < size) {
      result.add(this[last..-1])
    } else {
      result.add("")
    }
    return result
  }

  replace(from, to) {
    if (!(from is String) || from.isEmpty) {
      Fiber.abort("From must be a non-empty string.")
    } else if (!(to is String)) {
      Fiber.abort("To must be a string.")
    }

    var result = ""

    var last = 0
    var index = 0

    var fromSize = from.byteCount_
    var size = byteCount_

    while (last < size && (index = indexOf(from, last)) != -1) {
      result = result + this[last...index] + to
      last = index + fromSize
    }

    if (last < size) result = result + this[last..-1]

    return result
  }

  trim() { trim_("\t\r\n ", true, true) }
  trim(chars) { trim_(chars, true, true) }
  trimEnd() { trim_("\t\r\n ", false, true) }
  trimEnd(chars) { trim_(chars, false, true) }
  trimStart() { trim_("\t\r\n ", true, false) }
  trimStart(chars) { trim_(chars, true, false) }

  trim_(chars, trimStart, trimEnd) {
    if (!(chars is String)) {
      Fiber.abort("Characters must be a string.")
    }

    var codePoints = chars.codePoints.toList

    var start
    if (trimStart) {
      while (start = iterate(start)) {
        if (!codePoints.contains(codePointAt_(start))) break
      }

      if (start == false) return ""
    } else {
      start = 0
    }

    var end
    if (trimEnd) {
      end = byteCount_ - 1
      while (end >= start) {
        var codePoint = codePointAt_(end)
        if (codePoint != -1 && !codePoints.contains(codePoint)) break
        end = end - 1
      }

      if (end < start) return ""
    } else {
      end = -1
    }

    return this[start..end]
  }

  *(count) {
    if (!(count is Num) || !count.isInteger || count < 0) {
      Fiber.abort("Count must be a non-negative integer.")
    }
    // The multiplier needs its own ceiling: with an empty receiver the product
    // is 0 whatever the count, so `"" * 1e12` passed the size check and still
    // looped 1e12 times. Both an empty receiver and a huge count return here.
    if (this.count == 0 || count == 0) return ""
    if (count > 1000000) {
      Fiber.abort("Count is too large.")
    }
    // 32 MiB, not 64: the doubling below keeps one extra chunk alive, so the
    // peak is about twice the result.
    if (count * this.byteCount_ > 33554432) {
      Fiber.abort("Resulting string is too large.")
    }

    // Build by doubling. Concatenating one copy at a time is quadratic (each
    // `+` allocates and copies the whole prefix), so "x" * 1000000 took over
    // 30 s of the only worker even though the result is 1 MB.
    var result = ""
    var chunk = this
    var remaining = count
    while (remaining > 0) {
      if (remaining % 2 == 1) result = result + chunk
      remaining = (remaining / 2).truncate
      if (remaining > 0) chunk = chunk + chunk
    }
    return result
  }

  // Add lower and upper case from https://github.com/wren-lang/wren/issues/1134
  // The mapping is unchanged (ASCII plus the Latin-1 blocks), but only the code
  // points that actually map are rebuilt: everything else is kept as verbatim
  // slices. Allocating one string per code point cost ~0.4us per character, and
  // lower() runs on every header name, header value and URL of an HTTP call.
  lower {
    return lowerUpper_(true)
  }
  upper {
    return lowerUpper_(false)
  }
  lowerUpper_(toLower) {
    var size = byteCount_
    var parts = null
    var last = 0
    var off = iterate(null)
    // iterate() has no next offset at the last code point: it returns null, and
    // calling it again with that value is out of bounds.
    while (off != null && off != false) {
      var next = iterate(off)
      var nextOff = (next == null || next == false) ? size : next
      var c = codePointAt_(off)
      var mapped = c
      if (toLower) {
        if ((c >= 65 && c <= 90) || (c >= 192 && c <= 214) || (c >= 216 && c <= 222)) {
          mapped = c + 32
        }
      } else {
        if ((c >= 97 && c <= 122) || (c >= 224 && c <= 246) || (c >= 248 && c <= 254)) {
          mapped = c - 32
        }
      }
      if (mapped != c) {
        if (!parts) parts = []
        if (off > last) parts.add(this[last...off])
        // A malformed sequence rejects the whole conversion, as the old
        // per-code-point implementation did in String.fromCodePoint.
        if (mapped > 0x10ffff || mapped < 0) String.fromCodePoint(mapped)
        parts.add(String.fromCodePoint(mapped))
        last = nextOff
      }
      off = next
    }
    // Nothing to convert: the string already is in the requested case.
    if (!parts) return this
    if (last < size) parts.add(this[last..-1])
    return parts.join("")
  }

  // Escapes the five HTML specials in runs. The previous version built the
  // result one code point at a time with `output = output + ...`, which is
  // quadratic in the input length and allocates twice per character. Here only
  // a special forces a break, so a string without any is returned as-is and a
  // string with a few becomes a handful of slices.
  safe {
    var size = byteCount_
    var parts = null
    var last = 0
    var off = iterate(null)
    while (off) {
      var c = codePointAt_(off)
      var repl
      if (c == 38) {
        repl = "&amp;"
      } else if (c == 60) {
        repl = "&lt;"
      } else if (c == 62) {
        repl = "&gt;"
      } else if (c == 34) {
        repl = "&quot;"
      } else if (c == 39) {
        repl = "&apos;"
      }
      if (repl) {
        // Defer the list until the first special: the common case (a name or
        // a number in a template) has nothing to escape and allocates nothing.
        if (!parts) parts = []
        if (off > last) parts.add(this[last...off])
        parts.add(repl)
        // Every escaped character is ASCII, so the next byte starts the next
        // run.
        last = off + 1
      }
      off = iterate(off)
    }
    if (!parts) return this
    if (last < size) parts.add(this[last..-1])
    return parts.join("")
  }
  raw { HtmlNode.new(this) }
  toNum { Num.fromString(this) }
  toBool { toNum != 0 }
}

// A wrapper for a string of already-rendered HTML. HTML string literals and
// the output of `{{ }}` interpolation produce HtmlNodes so the escape
// machinery leaves them alone, while interpolated user data is escaped.
class HtmlNode is Sequence {
  construct new(string) {
    _string = string
  }

  toString { _string }
  raw { this }
  safe { this }
  +(other) { HtmlNode.new(_string + other.toString) }
  count { _string.count }
  iterate(iterator) { _string.iterate(iterator) }
  iteratorValue(iterator) { _string.iteratorValue(iterator) }
}

class StringByteSequence is Sequence {
  construct new(string) {
    _string = string
  }

  [index] { _string.byteAt_(index) }
  iterate(iterator) { _string.iterateByte_(iterator) }
  iteratorValue(iterator) { _string.byteAt_(iterator) }

  count { _string.byteCount_ }
}

class StringCodePointSequence is Sequence {
  construct new(string) {
    _string = string
  }

  [index] { _string.codePointAt_(index) }
  iterate(iterator) { _string.iterate(iterator) }
  iteratorValue(iterator) { _string.codePointAt_(iterator) }

  count { _string.count }
}

class List is Sequence {
  addAll(other) {
    for (element in other) {
      add(element)
    }
    return other
  }

  // Non-mutating: returns a new list in reverse order. Both spellings work,
  // matching the other zero-argument helpers on List.
  reverse() {
    var out = []
    for (i in 0...count) out.add(this[count - 1 - i])
    return out
  }

  sort() { sort {|low, high| low < high } }

  sort(comparer) {
    if (!(comparer is Fn)) {
      Fiber.abort("Comparer must be a function.")
    }
    quicksort_(0, count - 1, comparer)
    return this
  }

  quicksort_(low, high, comparer) {
    if (low >= high) return
    // Median-of-three pivot, then a three-way (Dutch national flag) partition:
    // elements equal to the pivot land in the middle and neither side recurses
    // on them. The old Lomuto partition sent every equal key to one side, so a
    // low-cardinality column was still O(n^2) (8,000 equal items took 2.9 s of
    // the only worker); a sorted or all-equal list is now one linear pass.
    var mid = low + ((high - low) / 2).truncate
    var t
    if (comparer.call(this[mid], this[low])) {
      t = this[mid]
      this[mid] = this[low]
      this[low] = t
    }
    if (comparer.call(this[high], this[low])) {
      t = this[high]
      this[high] = this[low]
      this[low] = t
    }
    if (comparer.call(this[high], this[mid])) {
      t = this[high]
      this[high] = this[mid]
      this[mid] = t
    }
    var pivot = this[mid]
    var lt = low
    var i = low
    var gt = high
    while (i <= gt) {
      if (comparer.call(this[i], pivot)) {
        t = this[lt]
        this[lt] = this[i]
        this[i] = t
        lt = lt + 1
        i = i + 1
      } else if (comparer.call(pivot, this[i])) {
        t = this[i]
        this[i] = this[gt]
        this[gt] = t
        gt = gt - 1
      } else {
        i = i + 1
      }
    }
    quicksort_(low, lt - 1, comparer)
    quicksort_(gt + 1, high, comparer)
  }

  toString { "[%(join(", "))]" }

  +(other) {
    var result = this[0..-1]
    for (element in other) {
      result.add(element)
    }
    return result
  }

  *(count) {
    if (!(count is Num) || !count.isInteger || count < 0) {
      Fiber.abort("Count must be a non-negative integer.")
    }
    // Same rules as String * : an empty receiver would make the product check
    // pass while the loop still ran `count` times, and the multiplier needs a
    // ceiling of its own (10,000,000 one-element addAll calls is minutes).
    if (this.count == 0 || count == 0) return []
    if (count > 1000000) {
      Fiber.abort("Count is too large.")
    }
    if (count * this.count > 10000000) {
      Fiber.abort("Resulting list is too large.")
    }

    var result = []
    for (i in 0...count) {
      result.addAll(this)
    }
    return result
  }
  first { count > 0 ? this[0] : null }

  // Adds [node] to an HTML interpolation list. HtmlNodes are already-safe and
  // stored raw; other values are escaped. Sequences (except String and Map)
  // are flattened so `{{ list.map{...} }}` renders each item without escaping
  // the markup produced by nested HTML literals.
  addHtml_(node) {
    if (node is HtmlNode) return addCore_(node)
    if (node.type == Bool && !node) return this
    if (node is String || node is Map) return addCore_(HtmlNode.new(node.toString.safe))
    if (node is Sequence) {
      for (element in node) addHtml_(element)
      return this
    }
    return addCore_(HtmlNode.new(node.toString.safe))
  }

  // Joins the elements of an HTML interpolation. Every element is an HtmlNode
  // by the time this runs, so it concatenates their raw strings.
  //
  // join() collects the element strings in a list and hands them to the native
  // joiner, which measures the total length once and copies once. The old loop
  // did `res = res + element.toString`, reallocating and copying the whole
  // accumulated document per element: quadratic in both elements and bytes, and
  // the single most expensive thing a template loop did.
  joinHtml_() { HtmlNode.new(join()) }
}

class Map is Sequence {
  keys { MapKeySequence.new(this) }
  values { MapValueSequence.new(this) }
  to(Class) { Class.new(this) }
  // `m.get(key)` was a common mistake (`Map does not implement 'get(_)'`);
  // mirror Config/Request with an optional default.
  get(key) { this[key] }
  get(key, default) { containsKey(key) ? this[key] : default }

  toString {
    var first = true
    var result = "{"

    for (key in keys) {
      if (!first) result = result + ", "
      first = false
      result = result + "%(key): %(this[key])"
    }

    return result + "}"
  }

  iteratorValue(iterator) {
    return MapEntry.new(
        keyIteratorValue_(iterator),
        valueIteratorValue_(iterator))
  }
}

class MapEntry {
  construct new(key, value) {
    _key = key
    _value = value
  }

  key { _key }
  value { _value }

  toString { "%(_key):%(_value)" }
  safe { toString.safe }
}

class MapKeySequence is Sequence {
  construct new(map) {
    _map = map
  }

  iterate(n) { _map.iterate(n) }
  iteratorValue(iterator) { _map.keyIteratorValue_(iterator) }
}

class MapValueSequence is Sequence {
  construct new(map) {
    _map = map
  }

  iterate(n) { _map.iterate(n) }
  iteratorValue(iterator) { _map.valueIteratorValue_(iterator) }
}

class Range is Sequence {}

class System {
  static print() {
  }

  static print(obj) {
    writeObject_(obj)
    return obj
  }

  static printAll(sequence) {
    for (object in sequence) writeObject_(object)
  }

  static write(obj) {
    writeObject_(obj)
    return obj
  }

  static log(obj) {
    writeObject_(obj)
    return obj
  }

  static writeAll(sequence) {
    for (object in sequence) writeObject_(object)
  }

  static writeObject_(obj) {
    var string = obj.toString
    if (string is String) {
      writeString_(string)
    } else {
      writeString_("[invalid toString]")
    }
  }
}

class ClassAttributes {
  self { _attributes }
  methods { _methods }
  construct new(attributes, methods) {
    _attributes = attributes
    _methods = methods
  }
  toString { "attributes:%(_attributes) methods:%(_methods)" }
}

class Date {
  static init(tz) { __tz = tz }
  // BIALET_TIMEZONE is read once at startup and is the default for every Date,
  // in every VM. Date.init() overrides it for the current VM. The native getter
  // always returns a string, so Date.tz is never null (the date primitives
  // reject a non-string zone).
  static tz { (__tz == null || __tz == "") ? Date.defaultZone_ : __tz }

  static fromString(date) { Date.fromString(date, Date.tz) }
  construct fromString(date, tz) {
    _tz = tz
    var f = date.split(" ")
    var d = f[0].split("-")
    var t = (f.count > 1 ? f[1] : "00:00:00").split(":")
    _seconds = t[2].toNum
    _minutes = t[1].toNum
    _hours = t[0].toNum
    _day = d[2].toNum
    _month = d[1].toNum
    _year = d[0].toNum
    validate_()
  }
  construct new(year, month, day, hours, minutes, seconds, tz) {
    _tz = tz
    _year = toNum_(year)
    _month = toNum_(month)
    _day = toNum_(day)
    _hours = toNum_(hours)
    _minutes = toNum_(minutes)
    _seconds = toNum_(seconds)
    validate_()
  }
  static new() { Date.fromString(Date.current_(Date.zoneName_(Date.tz)), Date.tz) }
  static new(date) { Date.new(date, Date.tz) }
  static new(date, tz) {
    if (date is Date) return date
    // A number is epoch seconds, the same unit as .unix, so a timestamp can go
    // straight back into a Date without a trip through fromUnix.
    if (date is Num) return Date.fromUnix(date, tz)
    return Date.fromString(date, tz)
  }
  static fromUnix(seconds) { Date.fromUnix(seconds, Date.tz) }
  static fromUnix(seconds, tz) { Date.fromString(Date.fromUnix_(seconds, Date.zoneName_(tz)), tz) }
  static new(year, month, day, hours, minutes, seconds) { Date.new(year, month, day, hours, minutes, seconds, Date.tz) }
  static new(year, month, day) { Date.new(year, month, day, 0, 0, 0, Date.tz) }
  static new(year, month, day, tz) { Date.new(year, month, day, 0, 0, 0, tz) }
  static now { Date.new() }

  toNum_(n) { n is Num ? n : (!n ? 0 : "%(n)".toNum) }

  // Both constructors land here after converting their fields. A field can
  // still be null (Num.fromString() returned null for text) or a non-finite
  // Num ("nan", "inf"), and out-of-range values used to reach mktime(), whose
  // odd results differ per platform (year 1800 is unrepresentable on macOS).
  validate_() {
    var fields = [_year, _month, _day, _hours, _minutes, _seconds]
    var names = ["year", "month", "day", "hours", "minutes", "seconds"]
    for (i in 0...fields.count) {
      var v = fields[i]
      if (!(v is Num) || v.isNan || v.isInfinity) {
        Fiber.abort("Date %(names[i]) must be a number.")
      }
    }
    if (_year < 1 || _year > 9999) Fiber.abort("Date year must be between 1 and 9999.")
    if (_month < 1 || _month > 12) Fiber.abort("Date month must be between 1 and 12.")
    if (_day < 1 || _day > 31) Fiber.abort("Date day must be between 1 and 31.")
    if (_hours < 0 || _hours > 23) Fiber.abort("Date hours must be between 0 and 23.")
    if (_minutes < 0 || _minutes > 59) Fiber.abort("Date minutes must be between 0 and 59.")
    if (_seconds < 0 || _seconds > 60) Fiber.abort("Date seconds must be between 0 and 60.")
  }

  seconds { _seconds }
  minutes { _minutes }
  hours { _hours }
  // Singular aliases: `.hour`, `.minute` and `.second` read the same fields.
  // The plural names stay for compatibility.
  second { _seconds }
  minute { _minutes }
  hour { _hours }
  day { _day }
  month { _month }
  year { _year }
  tz { _tz }
  // Changing the zone reinterprets the same wall-clock fields in a different
  // zone. The fields themselves are left alone.
  tz=(tz) { _tz = tz }
  // The native primitives take the zone as a TZ string, but the docs show
  // numeric UTC offsets such as `date.tz = -5` (UTC-5) and Date.new(...,-3).
  // POSIX TZ offsets count hours *west* of UTC, so "-3" meant UTC+3: every
  // numeric offset was applied with the wrong sign. A number becomes
  // "UTC<sign>h[:mm]" with the sign flipped.
  tzName_ { Date.zoneName_(_tz) }
  static zoneName_(tz) {
    if (tz == null) return ""
    if (!(tz is Num)) return tz
    if (tz.isNan || tz.abs >= 24) Fiber.abort("Timezone offset must be between -24 and 24 hours.")
    var minutes = (tz * 60).round
    var sign = minutes > 0 ? "-" : "+"
    minutes = minutes.abs
    var hours = (minutes / 60).floor
    minutes = minutes % 60
    if (minutes == 0) return "UTC%(sign)%(hours)"
    return "UTC%(sign)%(hours):%(minutes < 10 ? "0" : "")%(minutes)"
  }

  yyyy { _year.toString }
  yy { _year.toString.substring(2, 4) }
  mo { _month > 9 ? _month.toString : "0%(month)" }
  dd { _day > 9 ? _day.toString : "0%(day)" }
  hh { _hours > 9 ? _hours.toString : "0%(hours)" }
  mi { _minutes > 9 ? _minutes.toString : "0%(minutes)" }
  ss { _seconds > 9 ? _seconds.toString : "0%(seconds)" }

  dayOfWeek { Date.format_("\%w", year, month, day, hours, minutes, seconds, tzName_).toNum }
  weekOfYear { Date.format_("\%V", year, month, day, hours, minutes, seconds, tzName_).toNum }
  dayOfYear { Date.format_("\%j", year, month, day, hours, minutes, seconds, tzName_).toNum }
  unix { Date.unix_(year, month, day, hours, minutes, seconds, tzName_) }
  format(format) { Date.format_(format.replace("#", "\%"), year, month, day, hours, minutes, seconds, tzName_) }
  iso { toString }
  toString { "%(year)-%(mo)-%(dd) %(hh):%(mi):%(ss)" }
  diff(otherDate) { unix - otherDate.unix }
  // Seconds move an instant; days move a calendar date. `+`/`-` with a number
  // shift by seconds, so a day across a DST change is 23 or 25 hours. Use
  // addDays to keep the wall clock instead.
  + (o) {
    if (o is Date) {
      Fiber.abort("Date + Date is undefined: an instant plus an instant has no meaning. Subtract them (date - otherDate) for the seconds between them.")
    }
    if (!(o is Num) || o.isNan || o.isInfinity) {
      Fiber.abort("Date + expects a number of seconds.")
    }
    return Date.fromUnix(unix + o, _tz)
  }
  - (o) {
    if (o is Date) return unix - o.unix
    if (!(o is Num) || o.isNan || o.isInfinity) {
      Fiber.abort("Date - expects a number of seconds or a Date.")
    }
    return Date.fromUnix(unix - o, _tz)
  }
  // Shifts the civil date by [n] days and keeps the wall clock and zone. The
  // arithmetic runs on the year/month/day fields, so month ends, leap days,
  // year boundaries and DST changes come out right: Jan 31 + 1 day is Feb 1,
  // and 09:00 stays 09:00 even on the day the zone changes offset.
  addDays(n) {
    if (!(n is Num) || n.isNan || n.isInfinity || n != n.truncate) {
      Fiber.abort("Date.addDays expects a whole number of days.")
    }
    var civil = Date.fromJdn_(Date.jdn_(year, month, day) + n)
    return Date.new(civil[0], civil[1], civil[2], hours, minutes, seconds, _tz)
  }
  // Howard Hinnant's days_from_civil / civil_from_days
  // (http://howardhinnant.github.io/date_algorithms.html). The .truncate
  // divisions reproduce the C integer division the algorithm assumes.
  static jdn_(y, m, d) {
    y = m <= 2 ? y - 1 : y
    var era = ((y >= 0 ? y : y - 399) / 400).truncate
    var yoe = y - era * 400
    var doy = ((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5).truncate + d - 1
    var doe = yoe * 365 + (yoe / 4).truncate - (yoe / 100).truncate + doy
    return era * 146097 + doe - 719468
  }
  static fromJdn_(z) {
    z = z + 719468
    var era = ((z >= 0 ? z : z - 146096) / 146097).truncate
    var doe = z - era * 146097
    var yoe = ((doe - (doe / 1460).truncate + (doe / 36524).truncate - (doe / 146096).truncate) / 365).truncate
    var y = yoe + era * 400
    var doy = doe - (365 * yoe + (yoe / 4).truncate - (yoe / 100).truncate)
    var mp = ((5 * doy + 2) / 153).truncate
    var d = doy - ((153 * mp + 2) / 5).truncate + 1
    var m = mp < 10 ? mp + 3 : mp - 9
    y = m <= 2 ? y + 1 : y
    return [y, m, d]
  }
  cmp_(o) { diff(o) }
  < (o) { cmp_(o) <  0 }
  > (o) { cmp_(o) >  0 }
  <=(o) { cmp_(o) <= 0 }
  >=(o) { cmp_(o) >= 0 }
  // A Date is often absent (a nullable column, a parsed field). `date == null`
  // dispatches here and used to read null.unix; anything that is not a Date is
  // simply unequal.
  ==(o) { o is Date ? cmp_(o) == 0 : false }
  !=(o) { o is Date ? cmp_(o) != 0 : true }
}

class Query {
  construct new() {}

  // The native layer only binds null/bool/num/string parameters. Anything else
  // (HtmlNode, Date, ...) is stringified with toString so it binds as text
  // instead of being silently dropped, which would shift every later `?`
  // placeholder left and corrupt the row.
  static bindParams_(params) {
    if (params == null) return []
    // Iterating anything else (a JSON scalar, a missing request parameter, a
    // Map) used to reach Object.iteratorValue with a non-instance receiver.
    // Reject it as a Wren error instead.
    if (!(params is List)) Fiber.abort("Query parameters must be a list.")
    var result = []
    for (param in params) {
      if (param == null || param is Bool || param is Num || param is String) {
        result.add(param)
      } else {
        result.add(param.toString)
      }
    }
    return result
  }

  static fromString(string, params) { Query.new().query_(string, params) }
  static fetchFromString(string, params) { Query.new().fetch_(string, params) }
  // Stringify non-primitive params, then delegate to the native backends.
  query_(string, params) { queryRaw_(string, Query.bindParams_(params)) }
  fetch_(string, params) { fetchRaw_(string, Query.bindParams_(params)) }
  // Query methods, return last inserted ID. Keep only the parenthesized
  // zero-argument method: the no-paren fallback makes `query` call it, while a
  // getter alongside it would be a compile error.
  query() { query_(this, []) }
  query(param) { query_(this, param is List ? param : [param]) }
  query(p1, p2) { query_(this, [p1, p2]) }
  query(p1, p2, p3) { query_(this, [p1, p2, p3]) }
  query(p1, p2, p3, p4) { query_(this, [p1, p2, p3, p4]) }
  query(p1, p2, p3, p4, p5) { query_(this, [p1, p2, p3, p4, p5]) }
  query(p1, p2, p3, p4, p5, p6) { query_(this, [p1, p2, p3, p4, p5, p6]) }
  query(p1, p2, p3, p4, p5, p6, p7) { query_(this, [p1, p2, p3, p4, p5, p6, p7]) }
  // Fetch methods, return result as List
  fetch() { fetch_(this, []) }
  fetch(param) { fetch_(this, param is List ? param : [param]) }
  fetch(p1, p2) { fetch_(this, [p1, p2]) }
  fetch(p1, p2, p3) { fetch_(this, [p1, p2, p3]) }
  fetch(p1, p2, p3, p4) { fetch_(this, [p1, p2, p3, p4]) }
  fetch(p1, p2, p3, p4, p5) { fetch_(this, [p1, p2, p3, p4, p5]) }
  fetch(p1, p2, p3, p4, p5, p6) { fetch_(this, [p1, p2, p3, p4, p5, p6]) }
  fetch(p1, p2, p3, p4, p5, p6, p7) { fetch_(this, [p1, p2, p3, p4, p5, p6, p7]) }
  // A LIMIT token that starts a clause at the top level. Skips single-quoted
  // strings, double-quoted identifiers, `--` line comments, `/* */` block
  // comments and parenthesised subqueries, so "SELECT 'LIMIT'" and
  // "(SELECT ... LIMIT 1)" do not count.
  static isNameChar_(char) {
    var b = char.bytes[0]
    return (b >= 48 && b <= 57) || (b >= 65 && b <= 90) ||
           (b >= 97 && b <= 122) || b == 95 || b == 36
  }
  static wordAt_(sql, start, word) {
    var size = sql.byteCount_
    var len = word.byteCount_
    if (start + len > size) return false
    for (j in 0...len) {
      var a = sql[start + j].bytes[0]
      var b = word[j].bytes[0]
      if (a >= 97 && a <= 122) a = a - 32
      if (b >= 97 && b <= 122) b = b - 32
      if (a != b) return false
    }
    if (start > 0 && Query.isNameChar_(sql[start - 1])) return false
    if (start + len < size && Query.isNameChar_(sql[start + len])) return false
    return true
  }
  // True only when the text ends inside an open comment (`-- ...` with no
  // newline after it, or an unterminated `/*`). A closed trailing block comment
  // is safe: " LIMIT 1" appended after it is still part of the statement.
  static endsInComment_(sql) {
    var quote = null
    var inLine = false
    var inBlock = false
    var i = 0
    var n = sql.byteCount_
    while (i < n) {
      var c = sql[i]
      if (inLine) {
        if (c == "\n") inLine = false
        i = i + 1
        continue
      }
      if (inBlock) {
        if (c == "*" && i + 1 < n && sql[i+1] == "/") {
          inBlock = false
          i = i + 2
          continue
        }
        i = i + 1
        continue
      }
      if (quote != null) {
        if (c == quote) {
          if (i + 1 < n && sql[i+1] == quote) {
            i = i + 2
            continue
          }
          quote = null
        }
        i = i + 1
        continue
      }
      if (c == "'" || c == "\"") {
        quote = c
        i = i + 1
        continue
      }
      if (c == "-" && i + 1 < n && sql[i+1] == "-") {
        inLine = true
        i = i + 2
        continue
      }
      if (c == "/" && i + 1 < n && sql[i+1] == "*") {
        inBlock = true
        i = i + 2
        continue
      }
      i = i + 1
    }
    return inLine || inBlock
  }
  // True when a statement terminator appears outside strings and comments.
  // Appending " LIMIT 1" after it would be a second statement (and the prepare
  // path now refuses that); a final semicolon is stripped before this check, so
  // only a terminator followed by a comment reaches here.
  static hasTopLevelSemicolon_(sql) {
    var quote = null
    var inLine = false
    var inBlock = false
    var i = 0
    var n = sql.byteCount_
    while (i < n) {
      var c = sql[i]
      if (inLine) {
        if (c == "\n") inLine = false
        i = i + 1
        continue
      }
      if (inBlock) {
        if (c == "*" && i + 1 < n && sql[i+1] == "/") {
          inBlock = false
          i = i + 2
          continue
        }
        i = i + 1
        continue
      }
      if (quote != null) {
        if (c == quote) {
          if (i + 1 < n && sql[i+1] == quote) {
            i = i + 2
            continue
          }
          quote = null
        }
        i = i + 1
        continue
      }
      if (c == "'" || c == "\"") {
        quote = c
        i = i + 1
        continue
      }
      if (c == "-" && i + 1 < n && sql[i+1] == "-") {
        inLine = true
        i = i + 2
        continue
      }
      if (c == "/" && i + 1 < n && sql[i+1] == "*") {
        inBlock = true
        i = i + 2
        continue
      }
      if (c == ";") return true
      i = i + 1
    }
    return false
  }
  static hasLimit_(sql) {
    var size = sql.byteCount_
    var i = 0
    var depth = 0
    while (i < size) {
      var c = sql[i]
      if (c == "'") {
        i = i + 1
        while (i < size) {
          if (sql[i] == "'") {
            if (i + 1 < size && sql[i + 1] == "'") {
              i = i + 2
            } else {
              i = i + 1
              break
            }
          } else {
            i = i + 1
          }
        }
      } else if (c == "\"") {
        i = i + 1
        while (i < size && sql[i] != "\"") i = i + 1
        i = i + 1
      } else if (c == "-" && i + 1 < size && sql[i + 1] == "-") {
        i = i + 2
        while (i < size && sql[i] != "\n") i = i + 1
      } else if (c == "/" && i + 1 < size && sql[i + 1] == "*") {
        i = i + 2
        while (i + 1 < size && !(sql[i] == "*" && sql[i + 1] == "/")) i = i + 1
        i = i + 2
      } else {
        if (c == "(") {
          depth = depth + 1
        } else if (c == ")" && depth > 0) {
          depth = depth - 1
        } else if (depth == 0 && (c == "L" || c == "l") &&
                   Query.wordAt_(sql, i, "LIMIT")) {
          return true
        }
        i = i + 1
      }
    }
    return false
  }
  // First methods, return first result as Object
  // Streams the result set one row at a time. Each row is the same Map that
  // fetch() returns, but no list of rows is ever built, so a large SELECT uses
  // memory proportional to one row instead of the whole result. The loop lives
  // here because a foreign method cannot call back into the VM; the C side
  // only steps one row per call. A block that aborts leaves its cursor open
  // until the runtime closes it before the next run.
  //
  // Do not write to the same tables from inside the block: the cursor is mid
  // SELECT on the connection the write would use.
  each(fn) { each_([], fn) }
  each(params, fn) { each_(params is List ? params : [params], fn) }
  each_(params, fn) {
    var id = cursorOpen_(params)
    if (id < 0) return
    var row = cursorNext_(id)
    while (row != null) {
      fn.call(row)
      row = cursorNext_(id)
    }
    cursorClose_(id)
  }
  first_(params) {
    // Only SELECT statements can take a trailing "LIMIT 1". Appending it to an
    // UPDATE/DELETE/INSERT is a syntax error in SQLite >= 3.46 (UPDATE/DELETE
    // LIMIT support was removed there), and to an "UPDATE ... RETURNING" it
    // lands after the RETURNING clause, which most versions reject. A SELECT
    // that already has a top-level LIMIT is left untouched, so `.first()` is
    // idempotent.
    var sql = "%(this)".trim()
    // Drop a trailing semicolon first: "SELECT ...; " + " LIMIT 1" became a
    // second statement (the prepare path now refuses that) instead of a limit.
    while (sql.byteCount_ > 0 && sql[sql.byteCount_ - 1] == ";") {
      sql = sql[0...sql.byteCount_ - 1].trim()
    }
    // An unterminated trailing comment would swallow the appended LIMIT, so
    // leave the query as written and take the first row below. The check is
    // quote-aware: a "--" inside a string literal is not a comment (the old
    // `contains("--")` disabled LIMIT for any query mentioning it).
    if (sql.upper.startsWith("SELECT") && !Query.hasLimit_(sql) &&
        !Query.endsInComment_(sql) && !Query.hasTopLevelSemicolon_(sql)) {
      sql = sql + " LIMIT 1"
    }
    var res = fetch_(sql, params)
    return res is List && res.count > 0 ? res[0] : null
  }
  first() { first_([]) }
  first(param) { first_(param is List ? param : [param]) }
  first(p1, p2) { first_([p1, p2]) }
  first(p1, p2, p3) { first_([p1, p2, p3]) }
  first(p1, p2, p3, p4) { first_([p1, p2, p3, p4]) }
  first(p1, p2, p3, p4, p5) { first_([p1, p2, p3, p4, p5]) }
  first(p1, p2, p3, p4, p5, p6) { first_([p1, p2, p3, p4, p5, p6]) }
  first(p1, p2, p3, p4, p5, p6, p7) { first_([p1, p2, p3, p4, p5, p6, p7]) }
  val() { val([]) }
  val(param) {
    var res = first_(param is List ? param : [param])
    return res is Map ? res.values.join() : null
  }
  val(p1, p2) { val([p1, p2]) }
  val(p1, p2, p3) { val([p1, p2, p3]) }
  val(p1, p2, p3, p4) { val([p1, p2, p3, p4]) }
  val(p1, p2, p3, p4, p5) { val([p1, p2, p3, p4, p5]) }
  val(p1, p2, p3, p4, p5, p6) { val([p1, p2, p3, p4, p5, p6]) }
  val(p1, p2, p3, p4, p5, p6, p7) { val([p1, p2, p3, p4, p5, p6, p7]) }
  // Aggregates (MAX, SUM, ...) are NULL over an empty table, and
  // Num.fromString(null) raises. Treat a missing or non-numeric value as 0 so
  // arithmetic on `SELECT MAX(id) FROM empty`.toNum does not crash.
  static num_(value) { Num.fromString("%(value)") || 0 }
  toNum { Query.num_(val) }
  toNum(param) { Query.num_(val(param)) }
  toNum(p1, p2) { Query.num_(val(p1, p2)) }
  toNum(p1, p2, p3) { Query.num_(val(p1, p2, p3)) }
  toNum(p1, p2, p3, p4) { Query.num_(val(p1, p2, p3, p4)) }
  toNum(p1, p2, p3, p4, p5) { Query.num_(val(p1, p2, p3, p4, p5)) }
  toNum(p1, p2, p3, p4, p5, p6) { Query.num_(val(p1, p2, p3, p4, p5, p6)) }
  toNum(p1, p2, p3, p4, p5, p6, p7) {
    return Query.num_(val(p1, p2, p3, p4, p5, p6, p7))
  }
  toBool { toNum != 0 }
  toBool(param) { toNum(param) != 0 }
  toBool(p1, p2) { toNum(p1, p2) != 0 }
  toBool(p1, p2, p3) { toNum(p1, p2, p3) != 0 }
  toBool(p1, p2, p3, p4) { toNum(p1, p2, p3, p4) != 0 }
  toBool(p1, p2, p3, p4, p5) { toNum(p1, p2, p3, p4, p5) != 0 }
  toBool(p1, p2, p3, p4, p5, p6) { toNum(p1, p2, p3, p4, p5, p6) != 0 }
  toBool(p1, p2, p3, p4, p5, p6, p7) {
    return toNum(p1, p2, p3, p4, p5, p6, p7) != 0
  }
  order(col,direction, allowwedCols) { order(col, direction, allowwedCols, -1) }
  // The column is interpolated into the query text, so it must be an identifier
  // and nothing else. allowedCols is optional (documented as `.order(col, dir,
  // null)`), and with it null the old code pasted whatever string it was given
  // after ORDER BY: `.order(Request.get("sort"), "asc", null)` was injectable
  // ("(CASE WHEN ... THEN (SELECT ...) END)"), which defeats the point of the
  // allow-list. Letters, digits, '_' and '.' (table.column) are accepted, plus
  // double quotes so a caller can quote a reserved word; every character that
  // could end the clause, comment it out or start a subquery is rejected.
  static orderColumn_(col) {
    var value = col == null ? "" : "%(col)".trim()
    if (value.count == 0 || value.count > 64) Fiber.abort("Invalid ORDER BY column")
    for (char in value) {
      var b = char.bytes[0]
      if (!((b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
            b == 95 || b == 46 || b == 34)) {
        Fiber.abort("Invalid ORDER BY column: %(value)")
      }
    }
    return value
  }
  order(col, direction, allowedCols, limit) {
    if (allowedCols != null && allowedCols is List && allowedCols.count > 0 &&
        !allowedCols.contains(col)) col = allowedCols[0]
    col = Query.orderColumn_(col)
    var dir = direction is String ? direction.lower : "asc"
    if (dir != "asc" && dir != "desc") dir = "asc"
    if (limit > 0) {
      return Query.new("%(this) ORDER BY %(col) %(dir.upper) LIMIT %(limit)")
    }
    return Query.new("%(this) ORDER BY %(col) %(dir.upper)")
  }
  // Identifiers interpolated into SQL must be plain identifiers. Same rule as
  // orderColumn_ (minus quoting): a map key or table name that came from a
  // request could otherwise close the column list and append a VALUES clause.
  static identifier_(value, label) {
    var name = value == null ? "" : "%(value)".trim()
    if (name.count == 0 || name.count > 64) {
      Fiber.abort("Invalid %(label)")
    }
    for (char in name) {
      var b = char.bytes[0]
      if (!((b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95)) {
        Fiber.abort("Invalid %(label): %(name)")
      }
    }
    return name
  }
  save(values) {
    // Bool/Num/Null/String here mean the caller passed Request.get()/Request.json()
    // straight through; reject it instead of iterating it.
    if (values is Bool || values is Num || values is Null || values is String) {
      Fiber.abort("save expects a map or an instance")
    }
    var table = Query.identifier_(this, "table name")
    if (table.upper.startsWith("BIALET_")) return false
    var keys = []
    var cols = []
    var bind = []
    var params = []
    var colValues = []
    var v
    for (val in values) {
      v = val
      var isColumn = false
      if (v is MapEntry) {
        v = val.value
        var name = Query.identifier_(val.key, "column name")
        keys.add("`%(name)`")
        cols.add(name)
        isColumn = true
      }
      if (v is Date) {
        v = v.toString.replace("T", " ")
      }
      if (v is Query) {
        bind.add(v.toString)
      } else {
        bind.add("?")
        params.add(v)
      }
      if (isColumn) colValues.add(v)
    }
    // An instance iterates its field values, not MapEntries, so its column
    // names are unknown. They are the table's own columns in order, which is
    // also the order the fields were assigned (and the order a column-less
    // INSERT used). Without this the id could not be found and an instance
    // with an id went down the plain-INSERT path.
    if (cols.count == 0 && !(values is Map)) {
      var info = Query.fetchFromString("PRAGMA table_info(`%(table)`)", [])
      // Field order is the only column mapping an instance offers, so the count
      // has to match the table exactly. Zipping a short instance onto the first
      // columns would write each value into the wrong column; the old
      // column-less INSERT failed loudly instead.
      if (bind.count != info.count) {
        Fiber.abort("save(instance): the instance has %(bind.count) field(s) but table `%(table)` has %(info.count) column(s); include a field for every column")
      }
      for (i in 0...info.count) {
        var name = "%(info[i]["name"])"
        cols.add(name)
        keys.add("`%(name)`")
      }
      colValues = params
    }
    var idIndex = cols.indexOf("id")
    var hasId = idIndex >= 0 && idIndex < colValues.count && colValues[idIndex] != null
    var idValue = hasId ? colValues[idIndex] : null
    var k = keys.count > 0 ? "(%(keys.join(",")))" : ""
    var insert = "INSERT INTO `%(table)` %(k) VALUES (%(bind.join(',')))"
    // No id: a plain INSERT. REPLACE INTO silently deleted the row a UNIQUE
    // column collided with (and cascaded its children), so a signup form built
    // on the documented save() overwrote an existing account.
    if (!hasId) return Query.fromString(insert, params)
    // With an id: update the row in place. Only the listed columns change;
    // every other column keeps its value, and ON DELETE CASCADE never fires.
    var updates = []
    for (col in cols) {
      if (col != "id") updates.add("`%(col)` = excluded.`%(col)`")
    }
    // Query.fromString() executes (queryRaw_) and returns last_insert_rowid();
    // the value is discarded because it does not move on an upsert update.
    if (updates.count == 0) {
      Query.fromString("%(insert) ON CONFLICT(`id`) DO NOTHING", params)
    } else {
      Query.fromString("%(insert) ON CONFLICT(`id`) DO UPDATE SET %(updates.join(","))", params)
    }
    // An upsert-update does not move sqlite3_last_insert_rowid(), so the native
    // query() would return a stale id. The caller supplied this one.
    return "%(idValue)"
  }
}
