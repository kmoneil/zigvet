const std = @import("std");

const Smith = std.testing.Smith;

fn one(_: void, smith: *Smith) !void {
    var buf: [64]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    const copy = try std.heap.page_allocator.dupe(u8, input);
    try std.testing.expectEqualStrings(input, copy);
}

test "fuzz" {
    try std.testing.fuzz({}, one, .{});
}

// hint
//
// -    const copy = try std.heap.page_allocator.dupe(u8, input);
// +    const copy = try std.testing.allocator.dupe(u8, input);
// +    defer std.testing.allocator.free(copy);
