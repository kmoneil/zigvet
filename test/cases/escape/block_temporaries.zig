// An anonymous array of runtime values is a temporary of the block it is
// made in, and in a loop of the turn: kept past it in a local declared
// before the block or the loop, it points at memory past the end of its
// scope (#410). The turns of a loop share one stack slot for it, so what
// every turn kept reads the last turn's values. Stack memory of a turn kept
// by a list declared before the loop, through `append`, is the same.
const std = @import("std");

const Line = struct { points: []const [2]f32 };

fn plain(y: f32) f32 {
    var s: []const f32 = &.{};
    {
        s = &.{ y, y + 1 };
    }
    return s[1];
}

fn looped(ys: *const [2]f32) f32 {
    var kept: [2][]const f32 = undefined;
    for (ys, 0..) |y, i| {
        kept[i] = &.{ y, y + 1 };
    }
    return kept[0][0];
}

fn listed(gpa: std.mem.Allocator, ys: *const [2]f32) !f32 {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(gpa);
    for (ys) |y| try lines.append(gpa, .{ .points = &.{ .{ 0, y }, .{ 8, y } } });
    return lines.items[0].points[0][1];
}

fn listedNamed(gpa: std.mem.Allocator, ys: *const [2]f32) !f32 {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(gpa);
    for (ys) |y| {
        const pts = [_][2]f32{ .{ 0, y }, .{ 8, y } };
        try lines.append(gpa, .{ .points = &pts });
    }
    return lines.items[0].points[0][1];
}

// A loop's body written without braces is its turn too; a list the caller
// passes in, or one a pointer capture reaches, outlives the function; and
// what points into a loop's capture held by value is gone with the turn as
// well.
fn unbraced(ys: *const [4]f32) f32 {
    var kept: [4][]const f32 = undefined;
    var i: usize = 0;
    while (i < kept.len) : (i += 1) kept[i] = &.{ ys[i], 0 };
    return kept[0][0];
}
fn passedIn(gpa: std.mem.Allocator, ys: []const f32, out: *std.ArrayList([]const f32)) !void {
    for (ys) |y| try out.append(gpa, &.{ y, y + 1 });
}
fn intoEach(gpa: std.mem.Allocator, ys: []const f32, lists: []std.ArrayList([]const f32)) !void {
    for (lists) |*list| {
        for (ys) |y| try list.append(gpa, &.{ y, y + 1 });
    }
}
const Item = struct { name: [8]u8, len: usize };
fn captured(gpa: std.mem.Allocator, items: []const Item) !usize {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    for (items) |item| try names.append(gpa, item.name[0..item.len]);
    return names.items.len;
}
fn keyed(gpa: std.mem.Allocator, ns: []const u32) !usize {
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    defer seen.deinit(gpa);
    for (ns) |n| {
        var buf: [16]u8 = undefined;
        try seen.put(gpa, try std.fmt.bufPrint(&buf, "{d}", .{n}), n);
    }
    return seen.count();
}
// A labeled block's value made in a turn of a loop is the turn's.
fn labeledTurn(ys: *const [2]f32) f32 {
    var kept: [2][]const f32 = undefined;
    for (ys, 0..) |y, i| {
        kept[i] = blk: {
            break :blk &.{ y, y + 1 };
        };
    }
    return kept[0][0];
}

// Not reported: an array whose elements are all comptime-known, which is
// static; the same arrays kept in a local of their own block (an `if`'s
// branch without braces is not a block), or used only inside their block
// or turn; the value a labeled block breaks with, which is what the block
// gives, out of the blocks and turns the break leaves; kept by a list
// declared inside the turn, or by one emptied each
// turn and not named after the loop; kept by a list past a block that is
// not a loop's body, which is not followed; and given to the `insert` or
// `put` of a type not std's list or map by its written type, which may
// keep nothing, as a database's `insert` writes a row.
fn static(gpa: std.mem.Allocator, n: usize) !usize {
    var s: []const f32 = &.{};
    {
        s = &.{ 0, 8 };
    }
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(gpa);
    for (0..n) |_| try lines.append(gpa, .{ .points = &.{ .{ 0, 1 }, .{ 8, 1 } } });
    return s.len + lines.items.len;
}
fn sameBlock(y: f32) f32 {
    var s: []const f32 = &.{};
    s = &.{ y, y + 1 };
    return s[1];
}
fn branch(opt: ?f32) f32 {
    var s: []const f32 = &.{};
    if (opt) |v| s = &.{ v, v + 1 };
    return s[0];
}
fn labeled(y: f32, opt: ?f32) f32 {
    const s: []const f32 = blk: {
        if (opt) |v| break :blk &.{ v, y };
        break :blk &.{ y, y + 1 };
    };
    return s[1];
}
fn breaksOut(ys: []const f32) usize {
    const first: []const f32 = blk: {
        for (ys) |y| {
            if (y > 0) break :blk &.{ y, y + 1 };
        }
        break :blk &.{};
    };
    return first.len;
}
fn within(ys: []const f32) f32 {
    var total: f32 = 0;
    var s: []const f32 = &.{};
    for (ys) |y| {
        s = &.{ y, y + 1 };
        total += s[1];
    }
    return total;
}
fn turnList(gpa: std.mem.Allocator, ys: []const f32) !usize {
    var total: usize = 0;
    for (ys) |y| {
        var lines: std.ArrayList(Line) = .empty;
        defer lines.deinit(gpa);
        try lines.append(gpa, .{ .points = &.{ .{ 0, y }, .{ 8, y } } });
        total += lines.items.len;
    }
    return total;
}
fn emptied(gpa: std.mem.Allocator, ys: []const f32) !f32 {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(gpa);
    var total: f32 = 0;
    for (ys) |y| {
        lines.clearRetainingCapacity();
        try lines.append(gpa, .{ .points = &.{ .{ 0, y }, .{ 8, y } } });
        total += lines.items[0].points[0][1];
    }
    return total;
}
fn blockList(gpa: std.mem.Allocator, y: f32) !usize {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(gpa);
    {
        try lines.append(gpa, .{ .points = &.{ .{ 0, y }, .{ 8, y } } });
    }
    return lines.items.len;
}
fn Table(comptime T: type) type {
    return struct {
        last: ?T = null,
        fn insert(t: *@This(), comptime _: type, row: *const T) !void {
            t.last = row.*;
        }
    };
}
fn rows(table: *Table(f32), ys: []const f32) !void {
    for (ys) |y| {
        var row = y + 1;
        try table.insert(f32, &row);
    }
}

comptime {
    _ = &plain;
    _ = &looped;
    _ = &listed;
    _ = &listedNamed;
    _ = &unbraced;
    _ = &passedIn;
    _ = &intoEach;
    _ = &captured;
    _ = &keyed;
    _ = &labeledTurn;
    _ = &static;
    _ = &sameBlock;
    _ = &branch;
    _ = &labeled;
    _ = &breaksOut;
    _ = &within;
    _ = &turnList;
    _ = &emptied;
    _ = &blockList;
    _ = &rows;
}

// error
//
// :14:13: error: anonymous array made here leaves its block through local 's'
// :22:19: error: anonymous array made here leaves its block through local 'kept'
// :30:53: error: anonymous array made here is kept by `lines.append` past its turn of the loop
// :39:44: error: address of local 'pts' made here is kept by `lines.append` past its turn of the loop
// :51:47: error: anonymous array made here leaves its turn of the loop through local 'kept'
// :55:38: error: anonymous array made here is kept by `out.append` past its turn of the loop
// :59:43: error: anonymous array made here is kept by `list.append` past its turn of the loop
// :66:46: error: slice of a field of capture 'item' made here is kept by `names.append` past its turn of the loop
// :74:48: error: address of local 'buf' made here is kept by `seen.put` past its turn of the loop
// :83:24: error: anonymous array made here leaves its block through local 'kept'
