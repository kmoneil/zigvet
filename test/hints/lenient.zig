const std = @import("std");

pub fn contentLength(v: []const u8) !u64 {
    return std.fmt.parseInt(u64, v, 10) catch error.InvalidContentLength;
}

// hint
//
// -    return std.fmt.parseInt(u64, v, 10) catch error.InvalidContentLength;
// +    if (v.len == 0) return error.InvalidContentLength;
// +    for (v) |c| if (!std.ascii.isDigit(c)) return error.InvalidContentLength;
// +    return std.fmt.parseInt(u64, v, 10) catch error.InvalidContentLength;
