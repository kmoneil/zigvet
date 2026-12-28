// std.json asks a type for its hooks by name, with `std.meta.hasFn`, which
// sees only `pub` ones (#550). Each value below is written or read as if it
// had none: the test passes, with the secret in full.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Secret = struct {
    text: []const u8,

    fn jsonStringify(_: Secret, jws: anytype) !void {
        try jws.write("***");
    }
};

const Level = enum {
    low,
    high,

    const Self = @This();

    fn jsonParse(gpa: Allocator, source: anytype, options: std.json.ParseOptions) !Self {
        const n = try std.json.innerParse(u8, gpa, source, options);
        return if (n > 5) .high else .low;
    }

    fn jsonParseFromValue(_: Allocator, source: std.json.Value, _: std.json.ParseOptions) !Self {
        return if (source == .integer and source.integer > 5) .high else .low;
    }
};

test "the hook that masks it is never called" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.json.Stringify.value(Secret{ .text = "hunter2" }, .{}, &w);
    try std.testing.expectEqualStrings("{\"text\":\"hunter2\"}", w.buffered());
}

test "nor is the one that reads a number" {
    try std.testing.expectError(error.InvalidEnumTag, std.json.parseFromSlice(Level, std.testing.allocator, "9", .{}));
}

// Not reported: a hook that is `pub`, a helper that is none, and one of an
// untagged union, which std.json does not compile without it.
const Masked = struct {
    text: []const u8,

    pub fn jsonStringify(_: Masked, jws: anytype) !void {
        try jws.write("***");
    }
};

const Quoted = struct {
    text: []const u8,

    fn jsonParse(gpa: Allocator, text: []const u8) !Quoted {
        return .{ .text = try gpa.dupe(u8, text) };
    }
};

const Bits = extern union {
    whole: u32,
    parts: [2]u16,

    fn jsonStringify(bits: Bits, jws: anytype) !void {
        try jws.write(bits.whole);
    }
};

comptime {
    _ = Masked;
    _ = Quoted;
    _ = Bits;
}

// error
//
// :10:8: error: std.json never calls this `jsonStringify`: it is not `pub`, so `@hasDecl`, which std.json asks for it with, does not see it, and the value is written as if it had none, with nothing said
// :21:8: error: std.json never calls this `jsonParse`: it is not `pub`, so `@hasDecl`, which std.json asks for it with, does not see it, and the value is read as if it had none, with nothing said
// :26:8: error: std.json never calls this `jsonParseFromValue`: it is not `pub`, so `@hasDecl`, which std.json asks for it with, does not see it, and the value is read as if it had none, with nothing said
