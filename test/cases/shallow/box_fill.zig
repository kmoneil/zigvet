// An errdefer that destroys a box made with `create`, while what a fill
// given the same allocator put in it is left to a later failure (#396).
// `std.testing.checkAllAllocationFailures` over `make` reports the leak:
// when `check` fails, the box is freed and `t.arena` is not.
const std = @import("std");

const Tree = struct {
    arena: std.heap.ArenaAllocator,

    fn build(gpa: std.mem.Allocator) !Tree {
        var t: Tree = .{ .arena = .init(gpa) };
        errdefer t.arena.deinit();
        _ = try t.arena.allocator().alloc(u8, 64);
        return t;
    }

    fn deinit(t: *Tree) void {
        t.arena.deinit();
    }
};

fn check(gpa: std.mem.Allocator) !void {
    const buf = try gpa.alloc(u8, 8);
    gpa.free(buf);
}

pub fn make(gpa: std.mem.Allocator) !*Tree {
    const t = try gpa.create(Tree);
    {
        errdefer gpa.destroy(t);
        t.* = try Tree.build(gpa);
        try check(gpa);
    }
    return t;
}

// The release written, but after the step it should cover: the hint says
// to move it up.
pub fn late(gpa: std.mem.Allocator) !*Tree {
    const t = try gpa.create(Tree);
    errdefer gpa.destroy(t);
    t.* = try Tree.build(gpa);
    try check(gpa);
    errdefer t.deinit();
    try check(gpa);
    return t;
}

// Not reported: the fix, with what the fill made released right after it.
pub fn fixed(gpa: std.mem.Allocator) !*Tree {
    const t = try gpa.create(Tree);
    errdefer gpa.destroy(t);
    t.* = try Tree.build(gpa);
    errdefer t.deinit();
    try check(gpa);
    return t;
}

comptime {
    _ = &make;
    _ = &late;
    _ = &fixed;
}

// error
//
// :32:9: error: `gpa.destroy(t)` frees the box `t` points to, not what `Tree.build` put in `t.*`: when check fails here, that leaks
// :43:5: error: `gpa.destroy(t)` frees the box `t` points to, not what `Tree.build` put in `t.*`: when check fails here, that leaks
