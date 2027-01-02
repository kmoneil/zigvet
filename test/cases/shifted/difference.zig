// A difference shifted whole, with no parentheses (#583): a shift binds
// looser than `-`. The compiler accepts each, and `zig fmt` leaves them as
// they are.
const std = @import("std");

/// Milliseconds there and back, less the time at the server, which comes
/// in units of 1/1024 ms.
pub fn trip(total: u64, server: u64) u64 {
    return total -| server >> 10;
}

pub fn wrapped(a: u32, b: u32) u32 {
    return a -% b << 4;
}

pub fn below(limit: u64, bits: u6) u64 {
    return limit - 1 << bits;
}

pub fn twice(a: u32, b: u32, n: u5) u32 {
    return a - b >> n >> 1;
}

// Not reported.

/// The parentheses say which is meant.
pub fn grouped(a: u32, b: u32) u32 {
    return ((a - b) >> 4) + (a - (b >> 4));
}

/// Fixed point: the whole sum is shifted, and it is written so.
pub fn blend(a: u32, b: u32, f: u32) u32 {
    return (a * f) + (b * (0x4000 - f)) >> 14;
}

/// How a mask of `n` bits' top is written.
pub fn top(n: u5) u32 {
    return @as(u32, 1) << n - 1;
}

/// `1 >> 3` is 0, which nobody takes away.
pub fn lastByte(bits: u32) u32 {
    return bits - 1 >> 3;
}

test "the shift takes the whole difference" {
    try std.testing.expectEqual(0, trip(560, 512 << 10));
    try std.testing.expectEqual(48, 560 - ((512 << 10) >> 10));
}

comptime {
    _ = &wrapped;
    _ = &below;
    _ = &twice;
    _ = &grouped;
    _ = &blend;
    _ = &top;
    _ = &lastByte;
}

// error
//
// :9:28: error: Zig groups this as `(total -| server) >> 10`: a shift binds looser than `-|`, so it takes the whole difference, where a division, or a shift in Go or Swift, takes only what is beside it
// :13:19: error: Zig groups this as `(a -% b) << 4`: a shift binds looser than `-%`, so it takes the whole difference, where a division, or a shift in Go or Swift, takes only what is beside it
// :17:22: error: Zig groups this as `(limit - 1) << bits`: a shift binds looser than `-`, so it takes the whole difference, where a division, or a shift in Go or Swift, takes only what is beside it
// :21:18: error: Zig groups this as `(a - b) >> n >> 1`: a shift binds looser than `-`, so it takes the whole difference, where a division, or a shift in Go or Swift, takes only what is beside it
