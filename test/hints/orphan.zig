const std = @import("std");

fn keep(gpa: std.mem.Allocator, list: *std.ArrayList([]u8), s: []const u8) !void {
    try list.append(gpa, try gpa.dupe(u8, s));
}

// hint
//
// -    try list.append(gpa, try gpa.dupe(u8, s));
// +    const copy = try gpa.dupe(u8, s);
// +    errdefer gpa.free(copy);
// +    try list.append(gpa, copy);
