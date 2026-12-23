const std = @import("std");

fn joined(gpa: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, a);
    try list.appendSlice(gpa, b);
    return list.items;
}

// hint
//
// -    return list.items;
// +    return list.toOwnedSlice(gpa);
