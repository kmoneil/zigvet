// Vectors with padding, taken for their numbers alone (#572). To Zig's own
// x86_64 backend the vectors of a slice lie a multiple of 16 bytes apart,
// and LLVM pads those whose numbers hold no power of two.
const std = @import("std");

const Vec2 = @Vector(2, f32);
const Vec3 = @Vector(3, f32);

pub fn sum(points: []const Vec2) f32 {
    const numbers: []const f32 = @ptrCast(points);
    var total: f32 = 0;
    for (numbers) |n| total += n;
    return total;
}

/// Padded under every backend.
pub fn flat(points: []const Vec3) []const f32 {
    return @ptrCast(points);
}

pub fn pairs(points: *const [3]Vec2) *const [3][2]f32 {
    return @ptrCast(points);
}

pub fn save(w: *std.Io.Writer, points: []const Vec2) !void {
    try w.writeAll(std.mem.sliceAsBytes(points));
}

/// The padding of a local is whatever was there, and so is the hash.
pub fn hashed(v: Vec2) u64 {
    return std.hash.Wyhash.hash(0, std.mem.asBytes(&v));
}

/// So is a comparison's, and equal vectors differ by it.
pub fn same(a: Vec3, b: Vec3) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

// Not reported.

pub fn kept(points: []const [2]f32) []const f32 {
    return @ptrCast(points);
}

/// One vector's own numbers come first.
pub fn own(v: *const Vec2) *const [2]f32 {
    return @ptrCast(v);
}

/// Four numbers for each three, and the fourth is the padding.
pub fn slots(points: []const Vec3) []const [4]f32 {
    return @ptrCast(points);
}

pub fn wide(points: []const @Vector(4, f32)) []const f32 {
    return @ptrCast(points);
}

pub fn copy(to: []Vec2, from: []const Vec2) void {
    @memcpy(std.mem.sliceAsBytes(to), std.mem.sliceAsBytes(from));
}

pub fn checked(points: []const Vec2) ?[]const f32 {
    if (@sizeOf(Vec2) != 8) return null;
    return @ptrCast(points);
}

comptime {
    _ = &sum;
    _ = &flat;
    _ = &pairs;
    _ = &save;
    _ = &hashed;
    _ = &same;
    _ = &kept;
    _ = &own;
    _ = &slots;
    _ = &wide;
    _ = &copy;
    _ = &checked;
}

// error
//
// :10:34: error: `@ptrCast(points)` takes vectors, `@Vector(2, f32)`, for their numbers alone, and to Zig's own x86_64 backend, the Debug default on x86_64 Linux, the 8 bytes of each have 8 of padding after them, which is among the numbers there, while LLVM, in every release mode and on aarch64, adds none
// :18:12: error: `@ptrCast(points)` takes vectors, `@Vector(3, f32)`, for their numbers alone, and the 12 bytes of each have 4 of padding after them, which is among the numbers
// :22:12: error: `@ptrCast(points)` takes vectors, `@Vector(2, f32)`, for their numbers alone, and to Zig's own x86_64 backend, the Debug default on x86_64 Linux, the 8 bytes of each have 8 of padding after them, which is among the numbers there, while LLVM, in every release mode and on aarch64, adds none
// :26:20: error: `std.mem.sliceAsBytes(points)` gives `writeAll` the bytes of `@Vector(2, f32)`, and to Zig's own x86_64 backend, the Debug default on x86_64 Linux, the 8 bytes of each have 8 of padding after them, which goes along there, while LLVM, in every release mode and on aarch64, adds none
// :31:36: error: `std.mem.asBytes(&v)` gives `hash` the bytes of `@Vector(2, f32)`, and to Zig's own x86_64 backend, the Debug default on x86_64 Linux, the 8 bytes of each have 8 of padding after them, which goes along there, while LLVM, in every release mode and on aarch64, adds none
// :36:28: error: `std.mem.asBytes(&a)` gives `eql` the bytes of `@Vector(3, f32)`, and the 12 bytes of each have 4 of padding after them, which goes along
// :36:49: error: `std.mem.asBytes(&b)` gives `eql` the bytes of `@Vector(3, f32)`, and the 12 bytes of each have 4 of padding after them, which goes along
