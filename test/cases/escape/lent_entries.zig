// A directory walker's `next()` hands out each entry's `path` and
// `basename` in its own buffer, which its next call writes over and its
// `deinit()` frees, and an iterator's `next()` its `name` the same way: so
// a list or a map that keeps one past its turn of the loop reads another
// path, or freed memory (#386).
const std = @import("std");

var everything: std.ArrayList([]const u8) = .empty;

fn zigFiles(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !std.ArrayList([]const u8) {
    var list: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        try list.append(gpa, entry.path);
    }
    return list;
}
fn seen(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, out: *std.StringHashMapUnmanaged(void)) !void {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| try out.put(gpa, entry.path, {});
}
fn names(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, out: *std.ArrayList([]const u8)) !void {
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| try out.append(gpa, entry.name);
}
fn bases(io: std.Io, walker: *std.Io.Dir.Walker, out: *std.ArrayList([]const u8)) !void {
    while (try walker.next(io)) |entry| {
        const base = entry.basename;
        out.appendAssumeCapacity(std.mem.trimEnd(u8, base, "/"));
    }
}
const File = struct { path: []const u8, kind: std.Io.File.Kind };
fn files(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, out: *std.MultiArrayList(File)) !void {
    var walker = try std.Io.Dir.walkSelectively(dir, gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| try out.append(gpa, .{ .path = entry.path, .kind = entry.kind });
}
fn global(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| try everything.append(gpa, entry.path);
}

// Not reported: a copy kept; the bytes copied into a list of bytes; a list
// made in the turn, gone with it; a `std.BufSet`, which keeps a copy; a
// walker of the file's own, whose paths are the caller's, made by its own
// `walk` or declared its type.
fn copied(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, out: *std.ArrayList([]const u8)) !void {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const copy = try gpa.dupe(u8, entry.path);
        errdefer gpa.free(copy);
        try out.append(gpa, copy);
    }
}
fn joined(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, out: *std.ArrayList(u8)) !void {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| try out.appendSlice(gpa, entry.path);
}
fn turn(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !usize {
    var total: usize = 0;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(gpa);
        try parts.append(gpa, entry.basename);
        total += parts.items.len;
    }
    return total;
}
fn set(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !std.BufSet {
    var all = std.BufSet.init(gpa);
    errdefer all.deinit();
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| try all.insert(entry.path);
    return all;
}
const Walker = struct {
    all: []const []const u8,
    at: usize = 0,

    const Entry = struct { path: []const u8 };

    fn walk(all: []const []const u8) Walker {
        return .{ .all = all };
    }
    fn next(w: *Walker) ?Entry {
        if (w.at == w.all.len) return null;
        defer w.at += 1;
        return .{ .path = w.all[w.at] };
    }
};
fn own(gpa: std.mem.Allocator, all: []const []const u8, out: *std.ArrayList([]const u8)) !void {
    var walker = Walker.walk(all);
    while (walker.next()) |entry| try out.append(gpa, entry.path);
}
fn ownTyped(gpa: std.mem.Allocator, all: []const []const u8, out: *std.ArrayList([]const u8)) !void {
    var walker: Walker = .{ .all = all };
    while (walker.next()) |entry| try out.append(gpa, entry.path);
}
// An iterator of another type than `Dir`'s, here one a generic function
// makes, as a type from another file would be.
fn Catalog(comptime T: type) type {
    return struct {
        pub const Entry = struct { name: []const T };
        pub const Iterator = struct {
            names: []const []const T,
            at: usize = 0,

            pub fn next(it: *Iterator) ?Entry {
                if (it.at == it.names.len) return null;
                defer it.at += 1;
                return .{ .name = it.names[it.at] };
            }
        };
    };
}
const Words = Catalog(u8);
fn catalog(gpa: std.mem.Allocator, all: []const []const u8, out: *std.ArrayList([]const u8)) !void {
    var it: Words.Iterator = .{ .names = all };
    while (it.next()) |entry| try out.append(gpa, entry.name);
}
// A list of the file's own, whose `append` keeps a copy.
const Names = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList([]const u8) = .empty,

    fn append(n: *Names, name: []const u8) !void {
        const copy = try n.gpa.dupe(u8, name);
        errdefer n.gpa.free(copy);
        try n.list.append(n.gpa, copy);
    }
};
fn ownList(io: std.Io, dir: std.Io.Dir, out: *Names) !void {
    var walker = try dir.walk(out.gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| try out.append(entry.path);
}
// Stack memory a list keeps is not followed: here a list emptied each turn.
const Item = struct { name: [8]u8, len: usize };
fn scratch(gpa: std.mem.Allocator, items: []const Item) !usize {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var total: usize = 0;
    for (items) |item| {
        parts.clearRetainingCapacity();
        try parts.append(gpa, item.name[0..item.len]);
        total += parts.items.len;
    }
    return total;
}

comptime {
    _ = &zigFiles;
    _ = &seen;
    _ = &names;
    _ = &bases;
    _ = &files;
    _ = &global;
    _ = &copied;
    _ = &joined;
    _ = &turn;
    _ = &set;
    _ = &own;
    _ = &ownTyped;
    _ = &catalog;
    _ = &ownList;
    _ = &scratch;
}

// error
//
// :16:30: error: `entry.path` is kept by `list.append` past its turn of the loop, but `walker` writes over it on its next call to `next()` and frees it on `deinit()`: what is kept reads another path, or freed memory
// :23:58: error: `entry.path` is kept by `out.put` past its turn of the loop, but `walker` writes over it on its next call to `next()` and frees it on `deinit()`: what is kept reads another path, or freed memory
// :27:64: error: `entry.name` is kept by `out.append` past its turn of the loop, but `it` writes over it on its next call to `next()`: what is kept reads another name
// :31:22: error: `entry.basename` is kept by `out.appendAssumeCapacity` past its turn of the loop, but `walker` writes over it on its next call to `next()` and frees it on `deinit()`: what is kept reads another path, or freed memory
// :39:72: error: `entry.path` is kept by `out.append` past its turn of the loop, but `walker` writes over it on its next call to `next()` and frees it on `deinit()`: what is kept reads another path, or freed memory
// :44:68: error: `entry.path` is kept by `everything.append` past its turn of the loop, but `walker` writes over it on its next call to `next()` and frees it on `deinit()`: what is kept reads another path, or freed memory
