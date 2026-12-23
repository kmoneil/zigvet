const std = @import("std");

const Tree = struct {
    buf: []u8,

    fn build(gpa: std.mem.Allocator) !Tree {
        return .{ .buf = try gpa.alloc(u8, 64) };
    }

    fn deinit(t: *Tree, gpa: std.mem.Allocator) void {
        gpa.free(t.buf);
    }
};

fn check(gpa: std.mem.Allocator) !void {
    gpa.free(try gpa.alloc(u8, 8));
}

pub fn make(gpa: std.mem.Allocator) !*Tree {
    const t = try gpa.create(Tree);
    errdefer gpa.destroy(t);
    t.* = try Tree.build(gpa);
    try check(gpa);
    return t;
}

// hint
//
// -    t.* = try Tree.build(gpa);
// +    t.* = try Tree.build(gpa);
// +    errdefer t.deinit(gpa);
