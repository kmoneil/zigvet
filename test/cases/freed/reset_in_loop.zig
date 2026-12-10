// An arena reset inside a loop over memory allocated from that arena
// (#356): the reset frees what the loop still walks, so every turn after
// the first reads freed memory. It was met in a test that built its
// inputs with one arena and reset it each turn to keep memory flat.
const std = @import("std");

fn words(a: std.mem.Allocator) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(a, try a.dupe(u8, "one"));
    try list.append(a, try a.dupe(u8, "two"));
    return list.items;
}

fn printed(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (try words(a)) |w| {
        std.debug.print("{s}\n", .{w});
        _ = arena.reset(.retain_capacity);
    }
}

// A `while` over a slice taken from the arena before the loop.
fn counted(gpa: std.mem.Allocator) !usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try words(a);
    var total: usize = 0;
    var i: usize = 0;
    while (i < all.len) : (i += 1) {
        total += all[i].len;
        _ = arena.reset(.free_all);
    }
    return total;
}

// Not reported: a second arena holds what each turn makes, and only it is
// reset.
fn printedUpper(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var turn: std.heap.ArenaAllocator = .init(gpa);
    defer turn.deinit();
    for (try words(arena.allocator())) |w| {
        std.debug.print("{s}\n", .{try std.ascii.allocUpperString(turn.allocator(), w)});
        _ = turn.reset(.retain_capacity);
    }
}

// Not reported: the reset is the last thing the loop does before it is
// left.
fn firstEmpty(gpa: std.mem.Allocator) !bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (try words(a)) |w| {
        if (w.len == 0) {
            _ = arena.reset(.free_all);
            return true;
        }
    }
    return false;
}

comptime {
    _ = &printed;
    _ = &counted;
    _ = &printedUpper;
    _ = &firstEmpty;
}

// error
//
// :20:9: error: `arena.reset(.retain_capacity)` frees what the loop on line 18 still walks: `try words(a)` is memory of `arena`, so every turn after this one reads freed memory
// :34:9: error: `arena.reset(.free_all)` frees what the loop on line 32 still walks: `all` is memory of `arena`, so every turn after this one reads freed memory
