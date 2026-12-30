const std = @import("std");

pub fn pixel(map: []const u8) @Vector(4, u8) {
    return std.mem.bytesToValue(@Vector(4, u8), map[0..4]);
}

// hint
//
// -    return std.mem.bytesToValue(@Vector(4, u8), map[0..4]);
// +    return std.mem.bytesToValue([4]u8, map[0..4]);
