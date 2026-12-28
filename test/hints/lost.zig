const std = @import("std");

const Stack = struct {
    gpa: std.mem.Allocator,
    undone: std.ArrayList(u32) = .empty,

    pub fn undo(s: *Stack, edit: u32) !void {
        s.undone.append(s.gpa, edit) catch {};
    }
};

// hint
//
// -        s.undone.append(s.gpa, edit) catch {};
// +        try s.undone.append(s.gpa, edit);
