// Values that used to reach a cast or an unbounded loop.
Test.assert(Num.fromString("nan") == null, "fromString rejects nan")
Test.assert(Num.fromString("inf") == null, "fromString rejects inf")
Test.assert(Num.fromString("1e999") == null, "fromString returns null for an overflowing literal")
Test.assert(Util.toNum("1e999") == 0, "Util.toNum maps an overflowing literal to 0")
Test.assert(Num.fromString("42") == 42, "fromString still parses an integer")
Test.assert(Num.fromString("4.5") == 4.5, "fromString still parses a decimal")

// A non-finite range endpoint used to iterate forever (ended only by
// RLIMIT_CPU). It is an empty range now.
var nanCount = 0
for (i in 0...(0 / 0)) nanCount = nanCount + 1
Test.assert(nanCount == 0, "a NaN endpoint makes an empty range")

var infCount = 0
for (i in 0...(1 / 0)) infCount = infCount + 1
Test.assert(infCount == 0, "an infinite endpoint makes an empty range")

var filled = Fiber.new { List.filled(100000000, 0) }
filled.try()
Test.assert(filled.error != null, "List.filled has a size ceiling")

var filledSmall = Fiber.new { List.filled(2000000, 0) }
filledSmall.try()
Test.assert(filledSmall.error != null, "List.filled rejects a list past 1M")

// An empty receiver made the product-based cap no cap at all: the loop still
// ran `count` times.
Test.assert("" * 1000000000 == "", "repeating an empty string returns empty")
Test.assert(([] * 1000000000).count == 0, "repeating an empty list returns empty")

var bigMultiplier = Fiber.new { "x" * 1000001 }
bigMultiplier.try()
Test.assert(bigMultiplier.error != null, "String * caps the multiplier")
var bigListMultiplier = Fiber.new { [1] * 1000001 }
bigListMultiplier.try()
Test.assert(bigListMultiplier.error != null, "List * caps the multiplier")

var repeat = Fiber.new { "x" * 1000000000 }
repeat.try()
Test.assert(repeat.error != null, "String * has a size ceiling")

var listRepeat = Fiber.new { [1] * 1000000000 }
listRepeat.try()
Test.assert(listRepeat.error != null, "List * has a size ceiling")

var randomLen = Fiber.new { Util.randomString(0 / 0) }
randomLen.try()
Test.assert(randomLen.error != null, "randomString rejects NaN")

// Equal keys are the common case for a low-cardinality column; a strict
// two-way partition made List.sort quadratic on them.
var equalList = List.filled(8000, 7)
equalList.sort()
Test.assert(equalList.count == 8000 && equalList[0] == 7 && equalList[7999] == 7,
            "sort handles thousands of equal keys")
var mixed = [3, 1, 2, 1, 3, 2, 1]
mixed.sort()
Test.assert(mixed.join(",") == "1,1,1,2,2,3,3", "sort still orders mixed keys")
mixed.sort {|a, b| a > b }
Test.assert(mixed.join(",") == "3,3,2,2,1,1,1", "sort honours a custom comparer")
