// An allocator that keeps its state in its own struct, copied by value
// while the original goes on allocating: the copy never learns of what the
// original did after it (#338). A literal's fields run in order, so
// `.arena = arena` copies before `keysOf(a)` allocates.
const std = @import("std");

const Records = struct {
    arena: std.heap.ArenaAllocator,
    keys: []const u64,

    fn deinit(self: *Records) void {
        self.arena.deinit();
    }
};

fn keysOf(a: std.mem.Allocator) error{OutOfMemory}![]const u64 {
    const keys = try a.alloc(u64, 4096);
    @memset(keys, 7);
    return keys;
}

pub fn build(gpa: std.mem.Allocator) error{OutOfMemory}!Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    _ = try a.alloc(u8, 16);
    return .{ .arena = arena, .keys = try keysOf(a) };
}

const Scratch = struct {
    fba: std.heap.FixedBufferAllocator,
    head: []u8,
};

pub fn split(buf: []u8) error{OutOfMemory}!Scratch {
    var fba = std.heap.FixedBufferAllocator.init(buf);
    const a = fba.allocator();
    var s: Scratch = undefined;
    s.fba = fba;
    s.head = try a.alloc(u8, 8);
    return s;
}

// Not reported: the copy made last, the usual hand-off, and allocation
// through the copy once it is made.
pub fn buildLast(gpa: std.mem.Allocator) error{OutOfMemory}!Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const keys = try keysOf(a);
    return .{ .arena = arena, .keys = keys };
}

pub fn buildThroughCopy(gpa: std.mem.Allocator) error{OutOfMemory}!Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    _ = try arena.allocator().alloc(u8, 16);
    var r: Records = .{ .arena = arena, .keys = &.{} };
    errdefer r.deinit();
    r.keys = try keysOf(r.arena.allocator());
    return r;
}

test "each frees what it made" {
    var r = try buildLast(std.testing.allocator);
    r.deinit();
    r = try buildThroughCopy(std.testing.allocator);
    r.deinit();
}

// error
//
// :27:24: error: 'arena' is copied here, and `keysOf(a)` after it allocates through the original, by `a`: a buffer the original adds then is not on the copy's list, so freeing the copy leaks it
// :39:13: error: 'fba' is copied here, and `a.alloc(u8, 8)` after it allocates through the original, by `a`: the copy's `end_index` stays where it was, so its next allocation hands out the same bytes again
