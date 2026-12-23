const std = @import("std");

fn cookie(logged_in: bool) ?[]const u8 {
    return if (logged_in) "b" else null;
}

test "logging in gives the session a new cookie" {
    const before = cookie(false);
    if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, "b"));
}

// hint
//
// -    if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, "b"));
// +    try std.testing.expect(before != null);
// +    if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, "b"));
