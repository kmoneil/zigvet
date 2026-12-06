// A `defer` or `errdefer` that releases a local, written after a step that
// can fail, has not run when that step returns the error, so the local is
// never released: the release comes too late, as one by hand does (#339).
const std = @import("std");

const Env = struct {
    n: u32,

    fn init(x: u32) !Env {
        if (x == 0) return error.Zero;
        return .{ .n = x };
    }

    fn deinit(self: *Env) void {
        self.* = undefined;
    }
};

fn mayFail(x: u32) !u32 {
    if (x == 0) return error.Zero;
    return x;
}

fn check(v: u32) !void {
    if (v > 9) return error.Big;
}

pub fn simple(gpa: std.mem.Allocator, x: u32) !u32 {
    const p = try gpa.create(u32);
    p.* = try mayFail(x);
    defer gpa.destroy(p);
    return p.*;
}

pub fn made(gpa: std.mem.Allocator, x: u32) !*u32 {
    const p = try gpa.create(u32);
    p.* = try mayFail(x);
    errdefer gpa.destroy(p);
    try check(p.*);
    return p;
}

pub fn block(gpa: std.mem.Allocator, x: u32) !u32 {
    const env = try gpa.create(Env);
    env.* = try Env.init(x);
    defer {
        env.deinit();
        gpa.destroy(env);
    }
    return env.n;
}

// Not reported: the `defer` right after the local is made, and an empty
// slice, which holds nothing to release.
pub fn right(gpa: std.mem.Allocator, x: u32) !u32 {
    const p = try gpa.create(u32);
    defer gpa.destroy(p);
    p.* = try mayFail(x);
    return p.*;
}

pub fn none(gpa: std.mem.Allocator, n: usize) !u8 {
    const bytes = try gpa.alloc(u8, n);
    if (bytes.len == 0) return error.Empty;
    defer gpa.free(bytes);
    @memset(bytes, 1);
    return bytes[0];
}

test "each frees what it made" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 1), try simple(gpa, 1));
    const p = try made(gpa, 1);
    gpa.destroy(p);
    try std.testing.expectEqual(@as(u32, 1), try block(gpa, 1));
    try std.testing.expectEqual(@as(u32, 1), try right(gpa, 1));
    try std.testing.expectEqual(@as(u8, 1), try none(gpa, 1));
}

// error
//
// :30:11: error: if mayFail fails here, the function returns before `defer gpa.destroy(p)` below, and 'p' is never released
// :37:11: error: if mayFail fails here, the function returns before `errdefer gpa.destroy(p)` below, and 'p' is never released
// :45:13: error: if Env.init fails here, the function returns before `defer gpa.destroy(env)` below, and 'env' is never released
