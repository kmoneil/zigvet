// A bound that is an array's length is known at comptime, so
// `@min(in.len, buf.len)` with `buf: [256]u64` is a u9, as
// `@min(in.len, 256)` is, and `n * 8` overflows from 64 (#364).
const std = @import("std");

/// The issue's own: as many of `in` as fit in a fixed buffer, in bytes.
pub fn bytesCopied(in: []const u64) usize {
    var buf: [256]u64 = undefined;
    const n = @min(in.len, buf.len);
    @memcpy(buf[0..n], in[0..n]);
    const bytes = n * 8;
    return bytes;
}

/// Through a pointer to the array.
pub fn fill(in: []const u8, out: *[16]u8) usize {
    const n = @min(in.len, out.len);
    @memcpy(out[0..n], in[0..n]);
    return n * 2;
}

// Not reported.

/// A slice's length is known only when the code runs, and is a `usize`.
pub fn sliced(in: []const u8, out: []u8) usize {
    const n = @min(in.len, out.len);
    @memcpy(out[0..n], in[0..n]);
    return n * 2;
}

/// The local's type written, which widens it.
pub fn typed(in: []const u64) usize {
    var buf: [256]u64 = undefined;
    const n: usize = @min(in.len, buf.len);
    @memcpy(buf[0..n], in[0..n]);
    return n * 8;
}

comptime {
    _ = &bytesCopied;
    _ = &fill;
    _ = &sliced;
    _ = &typed;
}

// error
//
// :11:19: error: `n * 8` is computed in u9, the type `n` takes from `@min(in.len, buf.len)` with none written, the narrowest that holds the 256 the call can return, and overflows when the call returns 64 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :19:12: error: `n * 2` is computed in u5, the type `n` takes from `@min(in.len, out.len)` with none written, the narrowest that holds the 16 the call can return, and overflows when the call returns 16 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
