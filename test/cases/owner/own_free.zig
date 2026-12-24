// A type's own `free`, handed the allocator to free with, frees the value it
// is called on and never the allocator (#521). `make` frees the pair it made
// when it fails and nothing of its caller's, so `two` frees `first` once.
// `checked` does take the pair it is handed, and `given` frees it again.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Pair = struct {
    a: []const u8,
    b: ?[]const u8 = null,

    fn free(self: Pair, gpa: Allocator) void {
        gpa.free(self.a);
        if (self.b) |b| gpa.free(b);
    }
};

fn check(pair: Pair) error{TooLong}!void {
    if (pair.a.len > 100) return error.TooLong;
}

fn make(gpa: Allocator, text: []const u8) !Pair {
    const pair: Pair = .{ .a = try gpa.dupe(u8, text) };
    errdefer pair.free(gpa);
    try check(pair);
    return pair;
}

// Not reported: the errdefer in `make` frees another pair.
fn two(gpa: Allocator) ![2]Pair {
    const first = try make(gpa, "one");
    errdefer first.free(gpa);
    const second = try make(gpa, "two");
    return .{ first, second };
}

/// Takes `pair`, even when it fails.
fn checked(gpa: Allocator, pair: Pair) !Pair {
    errdefer pair.free(gpa);
    try check(pair);
    return pair;
}

fn given(gpa: Allocator, text: []const u8) !Pair {
    const pair = try make(gpa, text);
    errdefer pair.free(gpa);
    return try checked(gpa, pair);
}

const Store = struct {
    gpa: Allocator,
    pairs: std.ArrayList(Pair) = .empty,

    // Not reported: what the errdefer frees is not stored before the append.
    fn open(self: *Store, gpa: Allocator, text: []const u8) !void {
        const pair = try make(gpa, text);
        errdefer pair.free(gpa);
        self.gpa = gpa;
        try self.pairs.append(gpa, pair);
    }

    // Not reported: the allocator returned is not what the defer frees.
    fn measured(gpa: Allocator, text: []const u8) !struct { Allocator, usize } {
        const pair = try make(gpa, text);
        defer pair.free(gpa);
        return .{ gpa, pair.a.len };
    }
};

comptime {
    _ = &two;
    _ = &given;
    _ = &Store.open;
    _ = &Store.measured;
}

// error
//
// :47:16: error: checked frees 'pair' itself when it fails, and an errdefer here frees it again
