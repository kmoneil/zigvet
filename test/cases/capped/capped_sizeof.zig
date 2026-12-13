// `@sizeOf(T)` is a comptime_int, as a literal is, so in arithmetic on
// `@min(x, N)` it takes the call's narrow type: `n * @sizeOf(u64)` with
// `n = @min(in.len, 256)` is computed in u9 and overflows from 64 (#365).
const std = @import("std");

/// The issue's own: how many bytes of a 256-entry table `in` fills.
pub fn bytesFilled(in: []const u64) usize {
    const n = @min(in.len, 256);
    const bytes = n * @sizeOf(u64);
    return bytes;
}

const Info = extern struct { id: u32, flags: u16 };

/// A struct the file declares, whose size is at least its fields' (6),
/// and more with padding (8 here).
pub fn infoBytes(count: usize) usize {
    return @min(count, 256) * @sizeOf(Info);
}

// Not reported.

/// A size of one byte leaves the product in range.
pub fn byteCount(in: []const u8) usize {
    const n = @min(in.len, 256);
    return n * @sizeOf(u8);
}

/// The local's type written, which widens it.
pub fn widened(in: []const u64) usize {
    const n: usize = @min(in.len, 256);
    return n * @sizeOf(u64);
}

/// A type from another file, whose size the file does not show.
pub fn imported(count: usize, comptime T: type) usize {
    return @as(usize, @min(count, 256)) * @sizeOf(T);
}

comptime {
    _ = &bytesFilled;
    _ = &infoBytes;
    _ = &byteCount;
    _ = &widened;
    _ = &imported;
}

// error
//
// :9:19: error: `n * @sizeOf(u64)` is computed in u9, the type `n` takes from `@min(in.len, 256)` with none written, the narrowest that holds the 256 the call can return, and overflows when the call returns 64 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :18:12: error: `@min(count, 256) * @sizeOf(Info)` is computed in u9, the narrowest type that holds the 256 `@min(count, 256)` can return, and overflows when the call returns 86 or more (from less, where padding or the target makes `@sizeOf(Info)` more than 6): a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
