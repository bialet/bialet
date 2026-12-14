// List.join(sep) must reject a separator that is not a String. The C primitive
// read args[1] as an ObjString without validating it, so join(null) crashed the
// worker with SIGSEGV and join([","]) copied adjacent heap bytes into the
// result.
Test.assert(["a", "b"].join(",") == "a,b", "join with a string separator")
Test.assert([1, 2].join("-") == "1-2", "join stringifies elements")
Test.assert([].join(",") == "", "join of an empty list")

var nullSep = Fiber.new { ["a", "b"].join(null) }
nullSep.try()
Test.assert(nullSep.error != null, "join(null) aborts instead of crashing")

var numSep = Fiber.new { [1, 2].join(5) }
numSep.try()
Test.assert(numSep.error != null, "join(5) aborts instead of crashing")

var listSep = Fiber.new { ["a", "b"].join([","]) }
listSep.try()
Test.assert(listSep.error != null, "join([\",\"]) aborts instead of reading heap")

// The underscore primitive is public: validate the native entry point too.
var nativeSep = Fiber.new { ["a", "b"].joinNative(null) }
nativeSep.try()
Test.assert(nativeSep.error != null, "joinNative(null) aborts")
