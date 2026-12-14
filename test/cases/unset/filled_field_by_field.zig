// A struct made by `create` and filled one field at a time, a field with a
// default never set (#376). `create` returns undefined memory, and only a
// struct literal applies `= null`, so `extra` holds whatever bytes were
// there. Debug and ReleaseSafe fill new memory with 0xaa, which reads as
// null in an optional's flag; ReleaseFast reads the allocator's old bytes.
const std = @import("std");

const Extra = struct { buf: []u8 };

const Thing = struct {
    gpa: std.mem.Allocator,
    count: u32,
    extra: ?Extra = null,
    hits: u32 = 0,

    fn deinit(t: *Thing) void {
        if (t.extra) |e| t.gpa.free(e.buf);
        t.gpa.destroy(t);
    }
};

pub fn make(gpa: std.mem.Allocator, count: u32) error{OutOfMemory}!*Thing {
    const t = try gpa.create(Thing);
    t.gpa = gpa;
    t.count = count;
    return t;
}

// A function of the file the local is handed to is followed into: `note`
// only reads `count`, and `hits` is set there.
fn note(t: *Thing) void {
    t.hits = t.count;
}

pub fn made(gpa: std.mem.Allocator) error{OutOfMemory}!*Thing {
    const t = try gpa.create(Thing);
    t.gpa = gpa;
    t.count = 1;
    note(t);
    return t;
}

// Not reported: a literal in place, which applies every default, and a fill
// that leaves a field without a default for the caller.
pub fn makeLiteral(gpa: std.mem.Allocator, count: u32) error{OutOfMemory}!*Thing {
    const t = try gpa.create(Thing);
    t.* = .{ .gpa = gpa, .count = count };
    return t;
}

pub fn makePart(gpa: std.mem.Allocator) error{OutOfMemory}!*Thing {
    const t = try gpa.create(Thing);
    t.gpa = gpa;
    return t;
}

test "each is freed once" {
    const gpa = std.testing.allocator;
    const literal = try makeLiteral(gpa, 3);
    defer literal.deinit();
    const part = try makePart(gpa);
    part.* = .{ .gpa = gpa, .count = 0 };
    defer part.deinit();
}

// error
//
// :23:11: error: `t` is made by `create(Thing)` and filled field by field, but `t.extra` is never set: only a struct literal applies its default (`null`), so it holds whatever bytes the allocator gave, as does 1 more field with a default
// :36:11: error: `t` is made by `create(Thing)` and filled field by field, but `t.extra` is never set: only a struct literal applies its default (`null`), so it holds whatever bytes the allocator gave
