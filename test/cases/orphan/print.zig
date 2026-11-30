// An allocator's `print` in the arguments of a call that can fail (#300):
// `std.fmt.allocPrint` as Zig 0.17 names it, and what `zigdep --fix`
// rewrites it to. The text is made before `append` runs, and when
// `append` fails nothing has a name for it.
const std = @import("std");

pub fn keep(gpa: std.mem.Allocator, list: *std.ArrayList([]u8), n: u32) !void {
    try list.append(gpa, try gpa.print("{d}", .{n}));
}

pub fn keepZ(gpa: std.mem.Allocator, list: *std.ArrayList([:0]u8), n: u32) !void {
    try list.append(gpa, try gpa.printSentinel("{d}", .{n}, 0));
}

// Not reported: the text bound first, its release armed; an arena, which
// frees it with the rest; and a writer's `print`, which makes nothing.
pub fn keepBound(gpa: std.mem.Allocator, list: *std.ArrayList([]u8), n: u32) !void {
    const text = try gpa.print("{d}", .{n});
    errdefer gpa.free(text);
    try list.append(gpa, text);
}
pub fn keepArena(arena: std.mem.Allocator, list: *std.ArrayList([]u8), n: u32) !void {
    try list.append(arena, try arena.print("{d}", .{n}));
}
pub fn written(gpa: std.mem.Allocator, w: *std.Io.Writer, list: *std.ArrayList(void), n: u32) !void {
    try list.append(gpa, try w.print("{d}", .{n}));
}

comptime {
    _ = &keep;
    _ = &keepZ;
    _ = &keepBound;
    _ = &keepArena;
    _ = &written;
}

// error
//
// :8:26: error: what gpa.print makes here has no name, so if list.append fails after it, nothing releases it
// :12:26: error: what gpa.printSentinel makes here has no name, so if list.append fails after it, nothing releases it
