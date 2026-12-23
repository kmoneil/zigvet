const std = @import("std");

const Records = struct {
    arena: std.heap.ArenaAllocator,
    keys: []u64,
    more: []u64 = &.{},
};

pub fn build(gpa: std.mem.Allocator) !Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var a = arena.allocator();
    const keys = try a.alloc(u64, 4);
    var r: Records = .{ .arena = arena, .keys = keys };
    a = arena.allocator();
    r.more = try a.alloc(u64, 4);
    return r;
}

// hint
//
// -    a = arena.allocator();
// +    a = r.arena.allocator();
