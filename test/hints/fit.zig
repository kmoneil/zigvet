const std = @import("std");

fn id(buf: *[64]u8, n: u64) []const u8 {
    var digits: [10]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{n}) catch unreachable;
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

// hint, in other words
//
// -    var digits: [10]u8 = undefined;
// +    var digits: [20]u8 = undefined;
