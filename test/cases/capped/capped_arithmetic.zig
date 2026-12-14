// A bound written as arithmetic on constants, `max_threads - 1`, is
// worked out at comptime and narrows `@min` just as the number it comes
// to does (#381): `extra` is a u4, the narrowest type that holds 15, and
// `extra + 1` overflows when the call returns 15.
const std = @import("std");

const max_threads = 16;

/// Slots for up to max_threads threads, the caller's among them. Asked
/// for the maximum, the slice end panics.
pub fn used(threads: u32, items: usize) usize {
    var slots: [max_threads]u8 = @splat(0);
    const extra = @min(threads - 1, max_threads - 1, items - 1);
    for (slots[0 .. extra + 1]) |*s| s.* = 1;
    return extra + 1;
}

/// Straight on the call, the bound a sum of constants.
pub fn doubled(n: u32) u32 {
    return @min(n, max_threads + 1) * 2;
}

/// The operand arithmetic on constants too, a comptime_int as a literal is.
pub fn operand(n: u32) u32 {
    return @min(n, 15) + (max_threads - 15);
}

// Not reported.

/// The local's type written: the call's result is widened into it.
pub fn typed(threads: u32) usize {
    const extra: usize = @min(threads - 1, max_threads - 1);
    return extra + 1;
}

/// An operand with a type written: the sum takes usize.
const typed_max: usize = 16;
pub fn typedOperand(n: usize) usize {
    return @min(n, 15) + (typed_max - 15);
}

/// A bound with a side known only when the code runs.
pub fn runtime(n: u32, k: u32) u32 {
    return @min(n, max_threads - k) * 2;
}

comptime {
    _ = &used;
    _ = &doubled;
    _ = &operand;
    _ = &typed;
    _ = &typedOperand;
    _ = &runtime;
}

// error
//
// :14:21: error: `extra + 1` is computed in u4, the type `extra` takes from `@min(threads - 1, max_threads - 1, items - 1)` with none written, the narrowest that holds the 15 the call can return, and overflows when the call returns 15 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :15:12: error: `extra + 1` is computed in u4, the type `extra` takes from `@min(threads - 1, max_threads - 1, items - 1)` with none written, the narrowest that holds the 15 the call can return, and overflows when the call returns 15 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :20:12: error: `@min(n, max_threads + 1) * 2` is computed in u5, the narrowest type that holds the 17 `@min(n, max_threads + 1)` can return, and overflows when the call returns 16 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :25:12: error: `@min(n, 15) + (max_threads - 15)` is computed in u4, the narrowest type that holds the 15 `@min(n, 15)` can return, and overflows when the call returns 15 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
