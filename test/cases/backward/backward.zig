// A `for` from a number above 0 to a slice's length, where the slice may
// be shorter than that (#537): `1..0` panics, or in ReleaseFast goes on for
// some 2^64 turns.
const std = @import("std");

/// How many times s changes from one item to the next.
pub fn changes(s: []const u8) usize {
    var n: usize = 0;
    for (1..s.len) |i| {
        if (s[i] != s[i - 1]) n += 1;
    }
    return n;
}

pub const Glyph = struct { advance: f64, mark: bool = false };
pub const Info = struct { mark: bool };

/// The run split before each glyph that is not a mark. The assert says that
/// there are as many infos, not that there are any.
pub fn clusters(glyphs: []const Glyph, info: ?[]const Info) usize {
    const in = info orelse return 0;
    std.debug.assert(in.len == glyphs.len);
    var n: usize = 0;
    for (1..glyphs.len) |i| {
        if (!in[i].mark) n += 1;
    }
    return n;
}

/// A list's items, and a slice of one where two are needed.
pub const Line = struct {
    points: std.ArrayList([2]f32),

    pub fn length(l: *const Line) f32 {
        var sum: f32 = 0;
        for (1..l.points.items.len) |i| sum += @abs(l.points.items[i][0] - l.points.items[i - 1][0]);
        return sum;
    }

    pub fn turns(l: *const Line) usize {
        const points = l.points.items;
        if (points.len == 0) return 0;
        var n: usize = 0;
        for (2..points.len) |i| n += @intFromBool(points[i][1] < points[i - 1][1]);
        return n;
    }
};

/// Private, and given what a caller gives `sorted`.
pub fn sorted(items: []u32) []u32 {
    insertion(items);
    return items;
}

fn insertion(items: []u32) void {
    for (1..items.len) |i| {
        var j = i;
        while (j > 0 and items[j - 1] > items[j]) : (j -= 1) std.mem.swap(u32, &items[j - 1], &items[j]);
    }
}

// Not reported.

/// Asked first.
pub fn changesOr0(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 0;
    for (1..s.len) |i| n += @intFromBool(s[i] != s[i - 1]);
    return n;
}

/// Said to be so.
pub fn greatest(items: []const u32) u32 {
    std.debug.assert(items.len > 0);
    var best: usize = 0;
    for (1..items.len) |i| {
        if (items[i] > items[best]) best = i;
    }
    return items[best];
}

/// `1..1` for an empty slice.
pub fn changesAtLeast(s: []const u8) usize {
    var n: usize = 0;
    for (1..@max(1, s.len)) |i| n += @intFromBool(s[i] != s[i - 1]);
    return n;
}

/// The first is read before the rest, and stops an empty slice there.
pub fn least(items: []const u32) u32 {
    var m = items[0];
    for (1..items.len) |i| m = @min(m, items[i]);
    return m;
}

/// Private, and given two or more.
pub fn spread(items: []const u32) u32 {
    if (items.len < 2) return 0;
    return widest(items);
}

fn widest(items: []const u32) u32 {
    var gap: u32 = 0;
    for (1..items.len) |i| gap = @max(gap, items[i] -| items[i - 1]);
    return gap;
}

/// The first argument is the program's own name.
pub fn verbose(args: []const []const u8) bool {
    for (1..args.len) |i| {
        if (std.mem.eql(u8, args[i], "-v")) return true;
    }
    return false;
}

test "one item passes" {
    var two = [_]u32{ 2, 1 };
    try std.testing.expectEqual(0, changes("a"));
    try std.testing.expectEqual(1, changes("aab"));
    try std.testing.expectEqual(1, sorted(&two)[0]);
}

// error
//
// :9:10: error: `1..s.len` is `1..0` when `s` is empty, and nothing before the loop rules that out: a panic in Debug and ReleaseSafe, and some 2^64 turns in ReleaseFast, past the end of `s`
// :24:10: error: `1..glyphs.len` is `1..0` when `glyphs` is empty, and nothing before the loop rules that out: a panic in Debug and ReleaseSafe, and some 2^64 turns in ReleaseFast, past the end of `glyphs`
// :36:14: error: `1..l.points.items.len` is `1..0` when `l.points.items` is empty, and nothing before the loop rules that out: a panic in Debug and ReleaseSafe, and some 2^64 turns in ReleaseFast, past the end of `l.points.items`
// :44:14: error: `2..points.len` is `2..1` when `points` holds 1, and nothing before the loop rules that out: a panic in Debug and ReleaseSafe, and some 2^64 turns in ReleaseFast, past the end of `points`
// :56:10: error: `1..items.len` is `1..0` when `items` is empty, and nothing before the loop rules that out, nor before the call on line 51: a panic in Debug and ReleaseSafe, and some 2^64 turns in ReleaseFast, past the end of `items`
