// `@max` of a signed integer and a bound of 0 or more is never negative,
// and Zig types it unsigned (#574): `@max(len, 1)` of an `i64` is a u63, a
// constant taken from it is computed there, and it overflows where the
// signed type it is returned as would go below zero.
const std = @import("std");

/// Meant to be negative for a short text.
pub fn room(len: i64) i64 {
    return @max(len, 1) - 16;
}

/// The local takes the call's type.
pub fn indent(columns: i32) i32 {
    const wide = @max(columns, 1);
    return wide - 4;
}

/// `i >= 0` is always true of an unsigned counter, and the step overflows
/// at 0.
pub fn backwards(items: []const u32, last: i32) u32 {
    var total: u32 = 0;
    var i = @max(last, 0);
    while (i >= 0) : (i -= 1) total += items[@intCast(i)];
    return total;
}

/// What is left of a width, less a border.
pub fn inner(width: i32, used: i32) i32 {
    return @max(width - used, 0) - 2;
}

// Not reported.

/// It cannot go below 0.
pub fn page(number: i64) i64 {
    return (@max(number, 1) - 1) * 20;
}

/// The type written, straight on the call and for a local.
pub fn typed(len: i64) i64 {
    const least: i64 = @max(len, 1);
    return @as(i64, @max(len, 1)) - 16 + least - 16;
}

/// A negative bound leaves the result signed.
pub fn negative(len: i64) i64 {
    return @max(len, -1) - 16;
}

/// A constant with a signed type makes the arithmetic signed.
const margin: i64 = 16;
pub fn typedMargin(len: i64) i64 {
    return @max(len, 1) - margin;
}

/// Tested first.
pub fn tested(len: i64) i64 {
    const most = @max(len, 1);
    if (most < 16) return 0;
    return most - 16;
}

/// `end > start`, so the difference is 1 or more.
pub fn between(start: i64, end: i64) i64 {
    if (end > start) return @max(end - start, 0) - 1;
    return 0;
}

comptime {
    _ = &room;
    _ = &indent;
    _ = &backwards;
    _ = &inner;
    _ = &page;
    _ = &typed;
    _ = &negative;
    _ = &typedMargin;
    _ = &tested;
    _ = &between;
}

// error
//
// :9:12: error: `@max(len, 1) - 16` is computed unsigned, the type `@max(len, 1)` has as it never returns less than zero, and overflows when the call returns less than 16: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :15:12: error: `wide - 4` is computed unsigned, the type `wide` takes from `@max(columns, 1)` with none written, as the call never returns less than zero, and overflows when the call returns less than 4: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :23:23: error: `i -= 1` is computed unsigned, the type `i` takes from `@max(last, 0)` with none written, as the call never returns less than zero, and overflows when the call returns less than 1: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :29:12: error: `@max(width - used, 0) - 2` is computed unsigned, the type `@max(width - used, 0)` has as it never returns less than zero, and overflows when the call returns less than 2: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
