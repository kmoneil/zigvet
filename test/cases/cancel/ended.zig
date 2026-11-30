// A wait answered with null in a function whose every call ends a task on
// that null (#287): the null is how the cancel reaches the task, and the
// task returns on it, so nothing waits with the cancel spent. Reported
// still when a caller goes back to waiting after the null.
const std = @import("std");
const Io = std.Io;

const Queue = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    wake: Io.Condition = .init,
    item: ?u32 = null,

    /// The next item, or null when the task was canceled.
    fn next(q: *Queue) ?u32 {
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        while (q.item == null) {
            q.wake.wait(q.io, &q.mutex) catch return null;
        }
        defer q.item = null;
        return q.item;
    }

    /// The same, for a task that leaves its loop with `orelse return`.
    fn take(q: *Queue) ?u32 {
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        while (q.item == null) {
            q.wake.wait(q.io, &q.mutex) catch return null;
        }
        defer q.item = null;
        return q.item;
    }

    /// The same, for a task that goes back to waiting after the null.
    fn poll(q: *Queue) ?u32 {
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        while (q.item == null) {
            q.wake.wait(q.io, &q.mutex) catch return null;
        }
        defer q.item = null;
        return q.item;
    }
};

fn worker(q: *Queue, done: *Io.Event) void {
    defer done.set(q.io);
    while (q.next()) |item| {
        std.debug.print("{d}\n", .{item});
    }
}

fn taker(q: *Queue) void {
    while (true) {
        const item = q.take() orelse return;
        std.debug.print("{d}\n", .{item});
    }
}

fn poller(q: *Queue) void {
    while (true) {
        while (q.poll()) |item| {
            std.debug.print("{d}\n", .{item});
        }
    }
}

fn start(q: *Queue, done: *Io.Event) Io.ConcurrentError!void {
    var a = try q.io.concurrent(worker, .{ q, done });
    defer a.cancel(q.io);
    var b = try q.io.concurrent(taker, .{q});
    defer b.cancel(q.io);
    var c = try q.io.concurrent(poller, .{q});
    defer c.cancel(q.io);
}

comptime {
    _ = &start;
}

// error
//
// :41:41: error: whatever q.wake.wait returns comes back as `null`, error.Canceled included, as though the wait had finished, and the cancel is spent, since it is delivered once: a task that calls this in its loop runs on past it
