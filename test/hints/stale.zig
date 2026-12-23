const std = @import("std");

const Records = struct {
    arena: std.heap.ArenaAllocator,
    keys: []u64,
    more: []u64 = &.{},
};

pub fn build(gpa: std.mem.Allocator) !Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const keys = try a.alloc(u64, 4);
    var r: Records = .{ .arena = arena, .keys = keys };
    r.more = try a.alloc(u64, 4);
    return r;
}

// hint
//
// -    var r: Records = .{ .arena = arena, .keys = keys };
// -    r.more = try a.alloc(u64, 4);
// +    var r: Records = .{ .arena = arena, .keys = keys };
// +    r.more = try r.arena.allocator().alloc(u64, 4);
