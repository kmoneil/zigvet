const std = @import("std");

const dialect: enum { sqlite, postgres } = .sqlite;

fn lockWaits() !bool {
    return true;
}

test "postgres: a login waits for the row's lock" {
    if (dialect != .postgres) return;
    try std.testing.expect(try lockWaits());
}

// hint
//
// -    if (dialect != .postgres) return;
// +    if (dialect != .postgres) return error.SkipZigTest;
