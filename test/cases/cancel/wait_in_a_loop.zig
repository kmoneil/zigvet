// A wait whose error is dropped in a loop, in a function that is given
// its Io (#427): the loop goes round again with the cancel spent, whoever
// runs it, and a task that does may be started in another file. Std's
// sleep, the program's own sleep whose only error is the cancel, and a
// wait on a condition whose loop ends at a deadline.
const std = @import("std");
const Io = std.Io;

/// The program's own sleep: the only error it has is the cancel.
pub fn sleep(io: Io, ms: u32) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

pub fn waitStd(io: Io, busy: *std.atomic.Value(u32)) void {
    while (busy.load(.acquire) > 0) io.sleep(.fromMilliseconds(10), .awake) catch {};
}

pub fn waitWrapped(io: Io, busy: *std.atomic.Value(u32)) void {
    while (busy.load(.acquire) > 0) sleep(io, 10) catch {};
}

const Gate = struct {
    mutex: Io.Mutex = .init,
    ended: Io.Condition = .init,
    running: u32 = 0,
    at_once: u32 = 2,
};
var gate: Gate = .{};

/// A turn at the gate, or error.Overloaded after three waits. A cancel
/// that lands in the wait is dropped, and the loop waits again.
pub fn turn(io: Io) error{Overloaded}!void {
    gate.mutex.lockUncancelable(io);
    defer gate.mutex.unlock(io);
    var left: u32 = 3;
    while (gate.running >= gate.at_once) {
        if (left == 0) return error.Overloaded;
        left -= 1;
        gate.ended.waitTimeout(io, &gate.mutex, .{ .duration = .{ .raw = .fromNanoseconds(1000), .clock = .awake } }) catch {};
    }
    gate.running += 1;
}

// Not reported: a function with an Io of its own, which nothing shows a
// cancel for; a wait outside a loop; and one whose cancel is kept.
const Poller = struct {
    io: Io,
    done: bool = false,

    fn run(p: *Poller) void {
        while (!p.done) p.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
};

pub fn once(io: Io) void {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}

pub fn kept(io: Io, busy: *std.atomic.Value(u32)) Io.Cancelable!void {
    while (busy.load(.acquire) > 0) try io.sleep(.fromMilliseconds(10), .awake);
}

comptime {
    _ = &waitStd;
    _ = &waitWrapped;
    _ = &turn;
    _ = &Poller.run;
    _ = &once;
    _ = &kept;
}

// error
//
// :15:77: error: `catch {}` drops what io.sleep returns, error.Canceled included, which is delivered once
// :19:51: error: `catch {}` drops what sleep returns, error.Canceled included, which is delivered once
// :39:119: error: `catch {}` drops what gate.ended.waitTimeout returns, error.Canceled included, which is delivered once
