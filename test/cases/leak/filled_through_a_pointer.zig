// A local made empty is filled through a pointer by a call that can fail,
// and the `defer` that releases it is written after that call (#437):
// when the fill fails part way, what it had added is never released.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn addAll(gpa: Allocator, list: *std.ArrayList([]u8), names: []const []const u8) !void {
    for (names) |n| {
        const copy = try gpa.dupe(u8, n);
        errdefer gpa.free(copy);
        try list.append(gpa, copy);
    }
}

fn freeAll(gpa: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |it| gpa.free(it);
    list.deinit(gpa);
}

/// The cleanup of `list` is deferred after the call that fills it: when
/// that call fails on its second name, the first stays allocated.
pub fn count(gpa: Allocator, names: []const []const u8) !usize {
    var list: std.ArrayList([]u8) = .empty;
    try addAll(gpa, &list, names);
    defer freeAll(gpa, &list);
    return list.items.len;
}

// Not reported: the defer armed before the fill, and a first use that
// puts nothing in when it fails.
pub fn countArmed(gpa: Allocator, names: []const []const u8) !usize {
    var list: std.ArrayList([]u8) = .empty;
    defer freeAll(gpa, &list);
    try addAll(gpa, &list, names);
    return list.items.len;
}

pub fn one(gpa: Allocator, name: []u8) !usize {
    var list: std.ArrayList([]u8) = .empty;
    try list.append(gpa, name);
    defer list.deinit(gpa);
    return list.items.len;
}

comptime {
    _ = &count;
    _ = &countArmed;
    _ = &one;
}

// error
//
// :24:5: error: if addAll fails here, the function returns before `defer freeAll(gpa, &list)` below, and 'list' is never released
