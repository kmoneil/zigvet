const std = @import("std");

const Code = enum(u8) { ok = 0, cancel = 8, _ };

fn name(code: Code) ![]const u8 {
    return @tagName(code);
}

// hint
//
// -    return @tagName(code);
// +    return std.enums.tagName(Code, code) orelse "unknown";
