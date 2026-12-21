// `&`, `^` and `|` mixed without parentheses, in an order Zig groups left
// to right and C by how tightly each binds (#415). The compiler accepts
// each, and `zig fmt` leaves them as they are.
const std = @import("std");

/// The bits set in `a`, and those set in both `b` and `c`.
pub fn either(a: u64, b: u64, c: u64) u64 {
    return a | b & c;
}

/// The last byte of a character's UTF-8 form, which loses its 0x80.
pub fn continuation(c: u21) u8 {
    return @intCast(0x80 | c & 0x3f);
}

/// A row of a board, its operands on lines of their own.
pub fn grow(w: *u64, once: u64, opposite: u64, up_left: u64) void {
    w.* = once |
        opposite & up_left;
}

pub fn flip(a: u64, b: u64, c: u64) u64 {
    return a | b ^ c;
}

pub fn choose(a: u64, b: u64, c: u64, d: u64) u64 {
    return a ^ b & c & d;
}

/// Not reported: Zig and C group these the same way.
pub fn agree(a: u64, b: u64, c: u64, d: u64) u64 {
    const masked = a & b | c;
    const flipped = a & b ^ c | d;
    return masked | flipped | a << 8 | b + 1;
}

/// Not reported: the parentheses say which is meant.
pub fn grouped(a: u64, b: u64, c: u64) u64 {
    return (a | b) & c ^ (a | (b & c));
}

test "Zig groups each left to right" {
    const a: u64 = 0b0001;
    const b: u64 = 0b0110;
    const c: u64 = 0b0101;
    try std.testing.expectEqual((a | b) & c, either(a, b, c));
    try std.testing.expectEqual((a | b) ^ c, flip(a, b, c));
    try std.testing.expectEqual(0x29, continuation(0xe9));
}

comptime {
    _ = &grow;
    _ = &choose;
    _ = &agree;
    _ = &grouped;
}

// error
//
// :8:18: error: Zig groups this as `(a | b) & c`: `&`, `^` and `|` share one precedence, left to right, where C, Rust and Python bind `&` tighter than `^` and `^` tighter than `|`, and read `a | (b & c)`
// :13:30: error: Zig groups this as `(0x80 | c) & 0x3f`: `&`, `^` and `|` share one precedence, left to right, where C, Rust and Python bind `&` tighter than `^` and `^` tighter than `|`, and read `0x80 | (c & 0x3f)`
// :19:18: error: Zig groups this as `(once | opposite) & up_left`: `&`, `^` and `|` share one precedence, left to right, where C, Rust and Python bind `&` tighter than `^` and `^` tighter than `|`, and read `once | (opposite & up_left)`
// :23:18: error: Zig groups this as `(a | b) ^ c`: `&`, `^` and `|` share one precedence, left to right, where C, Rust and Python bind `&` tighter than `^` and `^` tighter than `|`, and read `a | (b ^ c)`
// :27:18: error: Zig groups this as `(a ^ b) & c & d`: `&`, `^` and `|` share one precedence, left to right, where C, Rust and Python bind `&` tighter than `^` and `^` tighter than `|`, and read `a ^ (b & c & d)`
