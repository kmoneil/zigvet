const std = @import("std");

const Code = enum(u8) { ok = 0, cancel = 8, _ };

fn name(code: Code) ![]const u8 {
    return @tagName(code);
}

// hint, in other words
//
// -    return @tagName(code);
// +    switch (code) {
// +        _ => return error.Unknown,
// +        else => {},
// +    }
// +    return @tagName(code);
