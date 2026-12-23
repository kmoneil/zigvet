const std = @import("std");

fn setFirst(gpa: std.mem.Allocator, list: *std.ArrayList(u32), n: usize) !void {
    const first = &list.items[0];
    for (0..n) |i| try list.append(gpa, @intCast(i));
    first.* = 7;
}

// hint
//
// -    const first = &list.items[0];
// -    for (0..n) |i| try list.append(gpa, @intCast(i));
// +    try list.ensureUnusedCapacity(gpa, n);
// +    const first = &list.items[0];
// +    for (0..n) |i| list.appendAssumeCapacity(@intCast(i));
