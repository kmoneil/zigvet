// A struct set up in place by an `init` that frees what the struct took when
// it fails, and the struct itself freed by the caller that made it: two
// allocations, each freed once (#538). A `deinit` that ends by freeing the
// struct too frees it twice.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Machine = struct {
    gpa: Allocator,
    a: []u8 = &.{},
    b: []u8 = &.{},

    fn init(m: *Machine, gpa: Allocator) error{OutOfMemory}!void {
        m.* = .{ .gpa = gpa };
        errdefer m.deinit();
        m.a = try gpa.alloc(u8, 16);
        m.b = try gpa.alloc(u8, 16);
    }

    fn deinit(m: *Machine) void {
        m.gpa.free(m.a);
        m.gpa.free(m.b);
    }

    // Not reported: init frees the buffers, and this the Machine.
    fn make(gpa: Allocator) error{OutOfMemory}!*Machine {
        const m = try gpa.create(Machine);
        errdefer gpa.destroy(m);
        try m.init(gpa);
        return m;
    }
};

const Engine = struct {
    gpa: Allocator,
    a: []u8 = &.{},

    /// Frees `e` itself, too, when it fails.
    fn init(e: *Engine, gpa: Allocator) error{OutOfMemory}!void {
        e.* = .{ .gpa = gpa };
        errdefer e.deinit();
        e.a = try gpa.alloc(u8, 16);
    }

    fn deinit(e: *Engine) void {
        e.gpa.free(e.a);
        e.gpa.destroy(e);
    }

    fn make(gpa: Allocator) error{OutOfMemory}!*Engine {
        const e = try gpa.create(Engine);
        errdefer gpa.destroy(e);
        try e.init(gpa);
        return e;
    }
};

comptime {
    _ = &Machine.make;
    _ = &Engine.make;
}

// error
//
// :53:13: error: e.init frees 'e' itself when it fails, and an errdefer here frees it again
