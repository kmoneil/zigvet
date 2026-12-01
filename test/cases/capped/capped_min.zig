// Arithmetic straight on `@min(x, N)` is computed in the narrow type
// `@min` gives its result, the narrowest unsigned integer that holds N
// (#314): `@min(h, 11)` is a u4, so `2 * @min(h, 11)` overflows from 8.
const std = @import("std");

/// A histogram weighting ported from C, where `2 * MIN(h, 11)` is
/// computed in `uint32_t`.
pub fn weigh(histogram: *[256]u32) u64 {
    var total: u64 = 0;
    for (histogram) |*h| {
        const adjust = 2 * @min(h.*, 11);
        h.* += adjust;
        total += adjust;
    }
    return total;
}

/// A slice's end: `@min(labels.len, 3)` is a u2, and 3 + 1 is past it.
pub fn firstLabels(labels: []const u8, other: *const [4]u8) []const u8 {
    return other[0 .. @min(labels.len, 3) + 1];
}

/// A shift drops the bits it shifts out, in every build mode.
pub fn scaled(n: usize) usize {
    return @min(n, 100) << 2;
}

/// A result location does not widen it.
pub fn stored(h: u32) u32 {
    const adjust: u32 = 2 * @min(h, 11);
    return adjust;
}

/// A bound the file names.
const max_depth = 20;

pub fn depthCost(depth: u32) u32 {
    return @min(depth, max_depth) * 3;
}

// Not reported.

/// Widened first.
pub fn widened(h: u32) u32 {
    return 2 * @as(u32, @min(h, 11));
}

/// A local declared wide.
pub fn local(h: u32) u32 {
    const first: u32 = @min(h, 11);
    return 2 * first;
}

/// Room left: 11 + 4 is 15, u4's largest.
pub fn roomy(h: u32) u32 {
    return @min(h, 11) + 4;
}

/// A signed argument: `@min` keeps i32.
pub fn signed(d: i32) i32 {
    return @min(d, 100) * 2;
}

/// A float.
pub fn coverage(cov: f32) f32 {
    return @round(@min(cov, 1) * 255);
}

/// An operand that is not a constant: the product takes u32.
pub fn runtime(h: u32, k: u32) u32 {
    return k * @min(h, 11);
}

/// Wrapping on purpose.
pub fn wrapping(h: u32) u4 {
    return @min(h, 11) *% 2;
}

/// At comptime, where an overflow is a compile error.
pub fn table(comptime n: usize) [2 * @min(n, 11)]u8 {
    return @splat(0);
}

comptime {
    _ = &weigh;
    _ = &firstLabels;
    _ = &scaled;
    _ = &stored;
    _ = &depthCost;
    _ = &widened;
    _ = &local;
    _ = &roomy;
    _ = &signed;
    _ = &coverage;
    _ = &runtime;
    _ = &wrapping;
    _ = &table;
}

// error
//
// :11:24: error: `2 * @min(h.*, 11)` is computed in u4, the narrowest type that holds the 11 `@min(h.*, 11)` can return, and overflows when the call returns 8 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :20:23: error: `@min(labels.len, 3) + 1` is computed in u2, the narrowest type that holds the 3 `@min(labels.len, 3)` can return, and overflows when the call returns 3 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :25:12: error: `@min(n, 100) << 2` is computed in u7, the narrowest type that holds the 100 `@min(n, 100)` can return, and drops the bits it shifts out when the call returns 32 or more, in every build mode
// :30:25: error: `2 * @min(h, 11)` is computed in u4, the narrowest type that holds the 11 `@min(h, 11)` can return, and overflows when the call returns 8 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :38:12: error: `@min(depth, max_depth) * 3` is computed in u5, the narrowest type that holds the 20 `@min(depth, max_depth)` can return, and overflows when the call returns 11 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
