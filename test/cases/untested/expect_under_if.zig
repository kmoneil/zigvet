// In a test, an expect that is the whole body of `if (optional) |v|` with
// no else (#438): `before` is null here, so nothing is expected and the
// test passes, under a name that says the two cookies differ.
const std = @import("std");

fn cookie(logged_in: bool) ?[]const u8 {
    return if (logged_in) "b" else null;
}

test "logging in gives the session a new cookie" {
    const before = cookie(false);
    const after = cookie(true).?;
    if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, after));
}

// Not reported: a null fails the test, or is expected not to be one first.
test "a cookie once logged in, a null failing it" {
    const after = cookie(true) orelse return error.TestExpectedValue;
    try std.testing.expectEqualStrings("b", after);
}
test "a cookie once logged in, expected first" {
    const before = cookie(true);
    try std.testing.expect(before != null);
    if (before) |v| try std.testing.expectEqualStrings("b", v);
}

// Not reported: a table's column that some cases leave out.
test "each case's cookie, where it has one" {
    const cases = [_]struct { logged_in: bool, want: ?[]const u8 }{
        .{ .logged_in = true, .want = "b" },
        .{ .logged_in = false, .want = null },
    };
    for (cases) |case| {
        const got = cookie(case.logged_in);
        try std.testing.expectEqual(case.want == null, got == null);
        if (case.want) |want| try std.testing.expectEqualStrings(want, got.?);
    }
}

comptime {
    _ = &cookie;
}

// error
//
// :13:5: error: nothing is expected when `before` is null: the `if` has no `else` and its body only expects, so the test passes with none of it run
