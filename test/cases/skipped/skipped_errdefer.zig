// A skip is an error return, so an `errdefer` in scope runs on it (#382):
// one that prints what a failure saw prints it for a test that only
// skipped, and `zig build test` shows it with a `failed command:` line on a
// run that passes. Through `std.log.err` the test runner counts an error
// logged, and the run fails.
const std = @import("std");

const log = std.log.scoped(.probe);

fn probe() []const u8 {
    return "skipped: the limit is too low";
}

/// What the probe printed, shown when the assertion fails, and when the
/// probe skips too.
fn checkProbe() !void {
    const out = probe();
    errdefer std.debug.print("probe printed:\n{s}\n", .{out});
    if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
    try std.testing.expectEqualStrings("limit: 64\n", out);
}

/// Through a scoped log, an error logged: the run fails.
fn checkLogged() !void {
    const out = probe();
    errdefer log.err("probe printed: {s}", .{out});
    if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
    try std.testing.expectEqualStrings("limit: 64\n", out);
}

test "the probe reports the limit" {
    const out = probe();
    errdefer std.debug.print("probe printed:\n{s}\n", .{out});
    const limit = std.mem.find(u8, out, ": ") orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings("limit", out[0..limit]);
}

// Not reported.

/// The skip returned before the `errdefer` is set.
fn skipFirst() !void {
    const out = probe();
    if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
    errdefer std.debug.print("probe printed:\n{s}\n", .{out});
    try std.testing.expectEqualStrings("limit: 64\n", out);
}

/// An `errdefer` that frees, which a skip should run.
fn frees(gpa: std.mem.Allocator) !void {
    const buf = try gpa.alloc(u8, 16);
    errdefer gpa.free(buf);
    if (buf.len < 32) return error.SkipZigTest;
    gpa.free(buf);
}

/// `info` prints nothing at the test runner's default level.
fn informs() !void {
    errdefer log.info("probe ran", .{});
    return error.SkipZigTest;
}

comptime {
    _ = &checkProbe;
    _ = &checkLogged;
    _ = &skipFirst;
    _ = &frees;
    _ = &informs;
}

// error
//
// :19:49: error: `return error.SkipZigTest` runs the `errdefer` on line 18, which calls `std.debug.print`: a skip is an error return, so a test that only skips prints what was meant for a failure, and `zig build test` shows it with a `failed command:` line on a run that passes
// :27:49: error: `return error.SkipZigTest` runs the `errdefer` on line 26, which calls `log.err`: a skip is an error return, and the test runner fails a run that logs an error, so a test that only skips fails it
// :34:54: error: `return error.SkipZigTest` runs the `errdefer` on line 33, which calls `std.debug.print`: a skip is an error return, so a test that only skips prints what was meant for a failure, and `zig build test` shows it with a `failed command:` line on a run that passes
