const std = @import("std");

const Error = error{ Invalid, Truncated };

const Parser = struct { failure: ?Error = null };

test "the error a parser kept" {
    const p: Parser = .{ .failure = error.Invalid };
    try std.testing.expectEqual(error.Invalid, p.failure);
}

// hint
//
// -    try std.testing.expectEqual(error.Invalid, p.failure);
// +    try std.testing.expectEqual(@as(?Error, error.Invalid), p.failure);
