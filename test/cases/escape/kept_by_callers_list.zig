// A temporary kept by a std list or map reached through a parameter leaves
// the function, as one stored through the parameter does (#411): the
// caller's list holds a slice of memory the next call writes over. So does
// what points into an `if`'s capture held by value.
const std = @import("std");

fn fill(gpa: std.mem.Allocator, out: *std.ArrayList([]const f32), y: f32) !void {
    try out.append(gpa, &.{ y, y + 1 });
}

const Holder = struct { items: std.ArrayList([]const f32) };
fn throughField(gpa: std.mem.Allocator, h: *Holder, y: f32) !void {
    try h.items.append(gpa, &.{ y, y * 2 });
}
fn pair(y: f32) [2]f32 {
    return .{ y, y + 1 };
}
fn callResult(gpa: std.mem.Allocator, out: *std.ArrayList([]const f32), y: f32) !void {
    try out.append(gpa, &pair(y));
}
fn keyed(gpa: std.mem.Allocator, seen: *std.StringHashMapUnmanaged(void), c: u8) !void {
    try seen.put(gpa, &[_]u8{ c, c }, {});
}
const Name = struct { bytes: [8]u8, len: usize };
fn captured(gpa: std.mem.Allocator, out: *std.ArrayList([]const u8), maybe: ?Name) !void {
    if (maybe) |n| try out.append(gpa, n.bytes[0..n.len]);
}

// Not reported: elements all comptime-known, which are static; a named
// local, usually pushed for the length of a call and popped by a `defer`;
// a list of the function's own, dropped before it returns; and a temporary
// given to a type not std's list or map.
fn static(gpa: std.mem.Allocator, out: *std.ArrayList([]const f32)) !void {
    try out.append(gpa, &.{ 0, 8 });
}
fn pushed(gpa: std.mem.Allocator, stack: *std.ArrayList([]const f32), y: f32) !f32 {
    const frame = [_]f32{ y, y + 1 };
    try stack.append(gpa, &frame);
    defer _ = stack.pop();
    return sum(stack.items);
}
fn sum(all: []const []const f32) f32 {
    var total: f32 = 0;
    for (all) |s| total += s[0];
    return total;
}
fn own(gpa: std.mem.Allocator, y: f32) !f32 {
    var list: std.ArrayList([]const f32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, &.{ y, y + 1 });
    return list.items[0][1];
}
const Log = struct {
    count: usize = 0,
    fn append(l: *Log, line: []const f32) void {
        l.count += line.len;
    }
};
fn logged(log: *Log, y: f32) void {
    log.append(&.{ y, y + 1 });
}

comptime {
    _ = &fill;
    _ = &throughField;
    _ = &callResult;
    _ = &keyed;
    _ = &captured;
    _ = &static;
    _ = &pushed;
    _ = &own;
    _ = &logged;
}

// error
//
// :8:25: error: anonymous array made here leaves fill through `out.append`
// :13:29: error: anonymous array made here leaves throughField through `h.items.append`
// :19:25: error: result of a call made here leaves callResult through `out.append`
// :22:23: error: array literal made here leaves keyed through `seen.put`
// :26:40: error: slice of a field of capture 'n' made here leaves captured through `out.append`
