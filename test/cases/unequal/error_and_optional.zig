const std = @import("std");

const Error = error{ Invalid, Truncated };

const Parser = struct {
    failure: ?Error = null,
    count: u32 = 0,

    fn parse(p: *Parser, text: []const u8) Error!u32 {
        if (text.len == 0) {
            p.failure = error.Truncated;
            return error.Truncated;
        }
        p.count += 1;
        return p.count;
    }
};

// `expectEqual` takes the two as `Error!?Error`, the error its error and
// the optional its payload, and says "expected error.Truncated, found
// error.Truncated" (#508).
test "the error a parser kept" {
    var p: Parser = .{};
    const want: Error = error.Truncated;
    _ = p.parse("") catch {};
    try std.testing.expectEqual(want, p.failure);
}

test "an error for a count" {
    var p: Parser = .{};
    _ = try p.parse("1");
    try std.testing.expectEqual(error.Truncated, p.count);
}

// Not reported: the optional unwrapped, the error as an optional, and an
// error union, which holds one as its error.
test "compared as one type" {
    var p: Parser = .{};
    try std.testing.expectEqual(error.Truncated, p.parse(""));
    try std.testing.expectEqual(error.Truncated, p.failure.?);
    try std.testing.expectEqual(@as(?Error, error.Truncated), p.failure);
}

// error
//
// :26:9: error: `want` is an error and `p.failure` a `?Error`, which `expectEqual` never finds equal: it takes the two as one type, an error union, with the error as its error and the other as its payload, and fails even when both hold the same error
// :32:9: error: `error.Truncated` is an error and `p.count` a `u32`, which `expectEqual` never finds equal: it takes the two as one type, an error union, with the error as its error and the other as its payload, and fails whatever they hold
