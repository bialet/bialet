#include "wren_primitive.h"

#include <limits.h>
#include <math.h>

// Validates that [value] is an integer within `[0, count)`. Also allows
// negative indices which map backwards from the end. Returns the valid positive
// index value. If invalid, reports an error and returns `UINT32_MAX`.
static uint32_t validateIndexValue(WrenVM* vm, uint32_t count, double value,
                                   const char* argName) {
  if(!validateIntValue(vm, value, argName))
    return UINT32_MAX;

  // Negative indices count from the end.
  if(value < 0)
    value = count + value;

  // Check bounds.
  if(value >= 0 && value < count)
    return (uint32_t)value;

  vm->fiber->error = wrenStringFormat(vm, "$ out of bounds.", argName);
  return UINT32_MAX;
}

bool validateFn(WrenVM* vm, Value arg, const char* argName) {
  if(IS_CLOSURE(arg))
    return true;
  RETURN_ERROR_FMT("$ must be a function.", argName);
}

bool validateNum(WrenVM* vm, Value arg, const char* argName) {
  if(IS_NUM(arg))
    return true;
  RETURN_ERROR_FMT("$ must be a number.", argName);
}

bool validateIntValue(WrenVM* vm, double value, const char* argName) {
  // NaN and infinities fail trunc(value) == value in the NaN case only for
  // infinity; both used to reach a cast to uint32_t/int, which is undefined
  // behavior (List.filled(1/0, 0), String.fromCodePoint(1e300)).
  // Range too: callers cast the double to int/uint32_t immediately after, and
  // 1e300 is integral but not representable (undefined behavior).
  if(isfinite(value) && trunc(value) == value && value >= (double)INT_MIN &&
     value <= (double)INT_MAX)
    return true;
  RETURN_ERROR_FMT("$ must be an integer.", argName);
}

bool validateInt(WrenVM* vm, Value arg, const char* argName) {
  // Make sure it's a number first.
  if(!validateNum(vm, arg, argName))
    return false;
  return validateIntValue(vm, AS_NUM(arg), argName);
}

bool validateKey(WrenVM* vm, Value arg) {
  if(wrenMapIsValidKey(arg))
    return true;

  RETURN_ERROR("Key must be a value type.");
}

uint32_t validateIndex(WrenVM* vm, Value arg, uint32_t count, const char* argName) {
  if(!validateNum(vm, arg, argName))
    return UINT32_MAX;
  return validateIndexValue(vm, count, AS_NUM(arg), argName);
}

bool validateString(WrenVM* vm, Value arg, const char* argName) {
  if(IS_STRING(arg))
    return true;
  RETURN_ERROR_FMT("$ must be a string.", argName);
}

uint32_t calculateRange(WrenVM* vm, ObjRange* range, uint32_t* length, int* step) {
  *step = 0;

  // Edge case: an empty range is allowed at the end of a sequence. This way,
  // list[0..-1] and list[0...list.count] can be used to copy a list even when
  // empty.
  if(range->from == *length &&
     range->to == (range->isInclusive ? -1.0 : (double)*length)) {
    *length = 0;
    return 0;
  }

  uint32_t from = validateIndexValue(vm, *length, range->from, "Range start");
  if(from == UINT32_MAX)
    return UINT32_MAX;

  // Bounds check the end manually to handle exclusive ranges.
  double value = range->to;
  if(!validateIntValue(vm, value, "Range end"))
    return UINT32_MAX;

  // Negative indices count from the end.
  if(value < 0)
    value = *length + value;

  // Convert the exclusive range to an inclusive one.
  if(!range->isInclusive) {
    // An exclusive range with the same start and end points is empty.
    if(value == from) {
      *length = 0;
      return from;
    }

    // Shift the endpoint to make it inclusive, handling both increasing and
    // decreasing ranges.
    value += value >= from ? -1 : 1;
  }

  // Check bounds.
  if(value < 0 || value >= *length) {
    vm->fiber->error = CONST_STRING(vm, "Range end out of bounds.");
    return UINT32_MAX;
  }

  uint32_t to = (uint32_t)value;
  *length = abs((int)(from - to)) + 1;
  *step = from < to ? 1 : -1;
  return from;
}
