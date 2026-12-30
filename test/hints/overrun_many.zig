const std = @import("std");

/// Clears `n` pixels of four bytes each.
pub fn clear(bytes: [*]u8, n: usize) void {
    const pixels: [*]align(1) @Vector(4, u8) = @ptrCast(bytes);
    for (pixels[0..n]) |*pixel| pixel.* = @as(@Vector(4, u8), @splat(0));
}

// hint
//
// -    const pixels: [*]align(1) @Vector(4, u8) = @ptrCast(bytes);
// +    const pixels: [*]align(1) [4]u8 = @ptrCast(bytes);
