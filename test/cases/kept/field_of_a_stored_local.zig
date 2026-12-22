// An errdefer frees a field of a local struct after the struct went into
// a list its caller keeps (#429): when the step after the append fails,
// the field is freed, the list still holds the struct, and the owner's
// `deinit` frees it again. `addName` is the same with the slice itself in
// the list.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Item = struct { name: []u8 };

const Box = struct {
    gpa: Allocator,
    items: std.ArrayList(Item) = .empty,

    /// The errdefer frees a field of `it` after `it` went into the list.
    fn add(b: *Box, arena: Allocator, name: []const u8) ![]const u8 {
        const it: Item = .{ .name = try b.gpa.dupe(u8, name) };
        errdefer b.gpa.free(it.name);
        try b.items.append(b.gpa, it);
        return arena.dupe(u8, name);
    }

    /// Control: the same with the slice itself in the list.
    fn addName(b: *Box, names: *std.ArrayList([]u8), arena: Allocator, name: []const u8) ![]const u8 {
        const copy = try b.gpa.dupe(u8, name);
        errdefer b.gpa.free(copy);
        try names.append(b.gpa, copy);
        return arena.dupe(u8, name);
    }

    fn deinit(b: *Box) void {
        for (b.items.items) |it| b.gpa.free(it.name);
        b.items.deinit(b.gpa);
    }
};

// Not reported: the store made the last step that can fail.
fn addLast(b: *Box, arena: Allocator, name: []const u8) ![]const u8 {
    const it: Item = .{ .name = try b.gpa.dupe(u8, name) };
    errdefer b.gpa.free(it.name);
    try b.items.ensureUnusedCapacity(b.gpa, 1);
    const copy = try arena.dupe(u8, name);
    b.items.appendAssumeCapacity(it);
    return copy;
}

comptime {
    _ = &Box.add;
    _ = &Box.addName;
    _ = &Box.deinit;
    _ = &addLast;
}

// error
//
// :18:9: error: `it.name` freed here if arena.dupe fails, but b.items already holds it
// :26:9: error: `copy` freed here if arena.dupe fails, but names already holds it
