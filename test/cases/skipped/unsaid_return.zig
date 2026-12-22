// A test that does not apply leaves by a bare `return` at its top (#439):
// the runner counts it passed, so "all tests passed" covers a test that
// ran nothing, and nothing a run prints says which.
const std = @import("std");
const builtin = @import("builtin");

const dialect: enum { sqlite, postgres } = .sqlite;

fn lockWaits() !bool {
    return true;
}

test "postgres: a login waits for the row's lock" {
    if (dialect != .postgres) return;
    try std.testing.expect(try lockWaits());
}

// The same after a line that says why, which a run that passes hides.
test "postgres: the lock is taken in key order" {
    if (dialect != .postgres) {
        std.debug.print("not postgres\n", .{});
        return;
    }
    try std.testing.expect(try lockWaits());
}

// Not reported: said as a skip, which the runner counts apart.
test "postgres: the same, said as a skip" {
    if (dialect != .postgres) return error.SkipZigTest;
    try std.testing.expect(try lockWaits());
}

// Not reported: the test has tested something by then, and a test that
// only names what to analyse has nothing to skip.
test "a login, and on postgres its lock" {
    try std.testing.expect(true);
    if (dialect != .postgres) return;
    try std.testing.expect(try lockWaits());
}
test {
    if (builtin.os.tag == .wasi) return;
    _ = &lockWaits;
}

// error
//
// :14:31: error: this `return` leaves the test when `dialect != .postgres`, before it has tested anything, and the test runner counts it passed, not skipped: nothing a run prints says the test did not run
// :22:9: error: this `return` leaves the test when `dialect != .postgres`, before it has tested anything, and the test runner counts it passed, not skipped: nothing a run prints says the test did not run
