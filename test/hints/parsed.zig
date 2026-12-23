const std = @import("std");

fn before(text: []const u8, now: i64) !i64 {
    const at = try std.fmt.parseInt(i64, text, 10);
    return now - at;
}

// hint
//
// -    return now - at;
// +    return std.math.sub(i64, now, at);
