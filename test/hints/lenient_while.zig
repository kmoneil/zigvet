const std = @import("std");

pub fn contentLength(v: []const u8) !u64 {
    return std.fmt.parseInt(u64, v, 10) catch error.InvalidContentLength;
}

// hint, in other words
//
// -    return std.fmt.parseInt(u64, v, 10) catch error.InvalidContentLength;
// +    if (v.len == 0) return error.InvalidContentLength;
// +    var i: usize = 0;
// +    while (i < v.len) : (i += 1) if (!std.ascii.isDigit(v[i])) return error.InvalidContentLength;
// +    return std.fmt.parseInt(u64, v, 10) catch error.InvalidContentLength;
