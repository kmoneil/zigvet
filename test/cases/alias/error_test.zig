// An error union is marked as not an error before any element of its
// initializer is evaluated, so a test of whether it holds an error, made in
// its own initializer, never finds one. That holds when the file does not
// declare the place an error union, since only an error union can be tested
// so (#324).
const std = @import("std");

const Reply = struct {
    code: u16,
    retried: bool,
};
const Slot = struct { reply: anyerror!Reply, n: u32 };

// `reply` holds an error before the assignment, so the `if` should take
// the error branch; it takes the other.
fn next(last: anyerror!Reply) anyerror!Reply {
    var reply = last;
    reply = .{ .code = 200, .retried = if (reply) |_| true else |_| false };
    return reply;
}
fn caught(s: *Slot) void {
    s.reply = .{ .code = 200, .retried = blk: {
        _ = s.reply catch break :blk false;
        break :blk true;
    } };
}
fn tried(s: *Slot) !void {
    s.* = .{ .n = 1, .reply = .{ .code = 200, .retried = (try s.reply).retried } };
}

// Not reported: the test is made before the assignment.
fn copied(last: anyerror!Reply) anyerror!Reply {
    var reply = last;
    const retried = if (reply) |_| true else |_| false;
    reply = .{ .code = 200, .retried = retried };
    return reply;
}

comptime {
    _ = &next;
    _ = &caught;
    _ = &tried;
    _ = &copied;
}

// error
//
// :18:44: error: reply read here, but the initializer is written straight into reply and has already stored reply as not an error
// :23:13: error: s.reply read here, but the initializer is written straight into s.reply and has already stored s.reply as not an error
// :28:63: error: s.reply read here, but the initializer is written straight into s.* and has already stored s.reply as not an error
