// A pointer to a few bytes cast to a pointer to a vector of as many (#569).
// LLVM moves what the lanes hold. Zig's own x86_64 backend, the Debug default
// on x86_64 Linux, moves 16 bytes for a vector of fewer, and 32 for one of
// 24, so there each store here overwrites what comes after its memory.
const std = @import("std");
const builtin = @import("builtin");

/// Stores one block of a picture: the last of a plane runs over its end.
fn storeBlock(plane: []u8, stride: usize, block: *const [8]@Vector(8, i16)) void {
    for (block, 0..) |row, y| {
        const to: *align(1) @Vector(8, u8) = @ptrCast(plane[y * stride ..][0..8]);
        to.* = @truncate(@as(@Vector(8, u16), @bitCast(row)));
    }
}

const V4 = @Vector(4, u8);

fn load4(p: [*]const u8) V4 {
    return @as(*align(1) const V4, @ptrCast(p)).*;
}

/// How far `bytes` goes without a space.
fn word(bytes: []const u8) usize {
    var i: usize = 0;
    while (bytes.len - i >= 8) : (i += 8) {
        const eight = @as(*align(1) const @Vector(8, u8), @ptrCast(bytes.ptr + i)).*;
        const spaces: u8 = @bitCast(eight == @as(@Vector(8, u8), @splat(' ')));
        if (spaces != 0) return i + @ctz(spaces);
    }
    while (i < bytes.len and bytes[i] != ' ') i += 1;
    return i;
}

fn move(at: *[3]f32, by: @Vector(3, f32)) void {
    const position: *align(4) @Vector(3, f32) = @ptrCast(at);
    position.* += by;
}

fn sum(x: *const [3]u64) u64 {
    return @reduce(.Add, @as(*align(8) const @Vector(3, u64), @ptrCast(x)).*);
}

fn pixel(map: []const u8) V4 {
    return std.mem.bytesToValue(V4, map[0..4]);
}

/// The vectors of a slice lie 16 bytes apart there.
fn pixels(map: []const u8) []align(1) const V4 {
    return @ptrCast(map);
}

/// As long as a vector of 16 is everywhere.
fn whole(p: [*]const u8) @Vector(16, u8) {
    return @as(*align(1) const @Vector(16, u8), @ptrCast(p)).*;
}

/// An array is as long as it says.
fn store8(p: [*]u8, v: @Vector(8, u8)) void {
    @as(*align(1) [8]u8, @ptrCast(p)).* = v;
}

/// By the pointer where the vector is as long as its lanes.
fn storeSized(p: [*]u8, v: @Vector(8, u8)) void {
    if (@sizeOf(@Vector(8, u8)) != 8) return store8(p, v);
    @as(*align(1) @Vector(8, u8), @ptrCast(p)).* = v;
}

fn storeAsked(p: [*]u8, v: @Vector(8, u8)) void {
    if (builtin.zig_backend == .stage2_llvm) {
        @as(*align(1) @Vector(8, u8), @ptrCast(p)).* = v;
    } else store8(p, v);
}

/// There are 16 to read.
fn half(x: *const [16]u8) @Vector(8, u8) {
    return @as(*align(1) const @Vector(8, u8), @ptrCast(x)).*;
}

/// A vector's own memory is as long as the backend has it.
fn last(rows: []const V4) *const V4 {
    return @ptrCast(&rows[rows.len - 1]);
}

test "each of them, with room after it" {
    var plane: [96]u8 = @splat(0);
    storeBlock(&plane, 8, &@splat(@splat(7)));
    try std.testing.expectEqual(7, plane[63]);
    try std.testing.expectEqual(7, load4(&plane)[3]);
    try std.testing.expectEqual(5, word("eight or nine words, and more of them"));
    var at: [8]f32 = @splat(1);
    move(at[0..3], @splat(1));
    try std.testing.expectEqual(2, at[2]);
    const numbers: [4]u64 = .{ 1, 2, 3, 4 };
    try std.testing.expectEqual(6, sum(numbers[0..3]));
    try std.testing.expectEqual(7, pixel(&plane)[0]);
    try std.testing.expectEqual(7, pixels(plane[0..64])[0][0]);
    try std.testing.expectEqual(7, whole(&plane)[0]);
    store8(&plane, @splat(1));
    storeSized(plane[8..], @splat(2));
    storeAsked(plane[16..], @splat(3));
    try std.testing.expectEqual(1, half(plane[0..16])[0]);
    try std.testing.expectEqual(4, last(&.{ @splat(3), @splat(4) })[0]);
}

// error
//
// :11:46: error: `@ptrCast(plane[y * stride ..][0..8])` points at a vector of 8 bytes, `@Vector(8, u8)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: a store overwrites the 8 after them, and a load faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
// :19:36: error: `@ptrCast(p)` points at a vector of 4 bytes, `@Vector(4, u8)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: the 12 after them are read too, which faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
// :26:59: error: `@ptrCast(bytes.ptr + i)` points at a vector of 8 bytes, `@Vector(8, u8)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: the 8 after them are read too, which faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
// :35:49: error: `@ptrCast(at)` points at a vector of 12 bytes, `@Vector(3, f32)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: a store overwrites the 4 after them, and a load faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
// :40:63: error: `@ptrCast(x)` points at a vector of 24 bytes, `@Vector(3, u64)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 32 for it: the 8 after them are read too, which faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
// :44:12: error: `std.mem.bytesToValue(V4, map[0..4])` loads a vector of 4 bytes, `@Vector(4, u8)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: the 12 after them are read too, which faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
// :49:12: error: `@ptrCast(map)` points at vectors of 4 bytes, `@Vector(4, u8)`, which lie 16 apart to Zig's own x86_64 backend, the Debug default on x86_64 Linux: each after the first is read from or stored to the wrong place there, while LLVM's, in every release mode and on aarch64, is right
