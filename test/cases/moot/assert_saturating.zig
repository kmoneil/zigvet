// A saturating `-|` or `+|` after an assert that rules out the case it
// saturates in (#390). In Debug and ReleaseSafe the assert panics first;
// in ReleaseFast and ReleaseSmall it is `unreachable`, a promise the
// optimizer keeps by dropping the saturation, so `indexOf(0)` gives 255
// there, where `-|` says 0.
const std = @import("std");
const assert = std.debug.assert;

/// The issue's own: an index plus one, or 0 for none, as an index.
noinline fn indexOf(found: u16) u8 {
    std.debug.assert(found != 0);
    return @intCast(found -| 1);
}

/// A count stepped down after an `unreachable` that rules out 0.
fn release(count: *u32) void {
    if (count.* == 0) unreachable;
    count.* -|= 1;
}

/// A step up after an assert that it is below its type's maximum.
fn following(id: u32) u32 {
    assert(id < std.math.maxInt(u32));
    return id +| 1;
}

// Not reported.

/// No assert: 0 stays 0, as `-|` says.
fn previous(n: usize) usize {
    return n -| 1;
}

/// The plain operator under the assert: the fix.
fn last(len: usize) usize {
    assert(len != 0);
    return len - 1;
}

/// A signed operand: `-| 1` stops at its type's minimum, not at 0.
fn lower(n: i32) i32 {
    assert(n != 0);
    return n -| 1;
}

/// Given another value between the assert and the subtraction.
fn restart(n: usize, start: usize) usize {
    var at = n;
    assert(at != 0);
    at = start;
    return at -| 1;
}

comptime {
    _ = &indexOf;
    _ = &release;
    _ = &following;
    _ = &previous;
    _ = &last;
    _ = &lower;
    _ = &restart;
}

// error
//
// :12:27: error: `found -| 1` stops at 0, a case the assert on line 11 rules out (`found != 0`): in ReleaseFast and ReleaseSmall an assert is a promise the optimizer keeps by dropping the saturation, so where `-|` was written to stop, it wraps, and in Debug and ReleaseSafe the assert panics first
// :18:13: error: `count.* -|= 1` stops at 0, a case `if (count.* == 0) unreachable` on line 17 rules out: in ReleaseFast and ReleaseSmall `unreachable` is a promise the optimizer keeps by dropping the saturation, so where `-|=` was written to stop, it wraps, and in Debug and ReleaseSafe it panics first
// :24:15: error: `id +| 1` stops at its type's maximum, a case the assert on line 23 rules out (`id < std.math.maxInt(u32)`): in ReleaseFast and ReleaseSmall an assert is a promise the optimizer keeps by dropping the saturation, so where `+|` was written to stop, it wraps, and in Debug and ReleaseSafe the assert panics first
