const std = @import("std");

const Parser = struct {
    const Error = error{ Invalid, Truncated };
    failure: ?Error = null,
};

test "the error a parser kept" {
    const p: Parser = .{ .failure = error.Invalid };
    try std.testing.expectEqual(error.Invalid, p.failure);
}

// hint
//
// -    try std.testing.expectEqual(error.Invalid, p.failure);
// +    try std.testing.expectEqual(@as(@TypeOf(p.failure), error.Invalid), p.failure);
