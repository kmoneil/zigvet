// A wait whose handler returns a value in its place (#284): `false`,
// `null`, an enum tag. To the caller it reads as the wait's having
// finished, and the cancel is spent, since std delivers error.Canceled
// once: a task that calls this in its loop runs on past its cancel.
const std = @import("std");
const Io = std.Io;

const Lease = struct {
    mutex: Io.Mutex = .init,
    held: bool = true,

    /// A cancel during the lock comes back as "not held".
    fn isHeld(l: *Lease, io: Io) bool {
        l.mutex.lock(io) catch return false;
        defer l.mutex.unlock(io);
        return l.held;
    }
};

const Freshness = enum { fresh, stale };

const Table = struct {
    mutex: Io.Mutex = .init,
    entries: [4]?u32 = @splat(null),
    freshness: Freshness = .fresh,

    fn get(t: *Table, io: Io, i: usize) ?u32 {
        t.mutex.lock(io) catch return null;
        defer t.mutex.unlock(io);
        return t.entries[i];
    }

    fn state(t: *Table, io: Io) Freshness {
        t.mutex.lock(io) catch return .stale;
        defer t.mutex.unlock(io);
        return t.freshness;
    }
};

// Not reported: the cancel armed again, error.Canceled let through, and a
// task's own function, whose result is what `cancel` on it returns.
fn rearmed(l: *Lease, io: Io) bool {
    l.mutex.lock(io) catch {
        io.recancel();
        return false;
    };
    defer l.mutex.unlock(io);
    return l.held;
}
fn passed(l: *Lease, io: Io) Io.Cancelable!bool {
    try l.mutex.lock(io);
    defer l.mutex.unlock(io);
    return l.held;
}
fn start(io: Io) Io.ConcurrentError!Io.Future(bool) {
    return io.concurrent(poll, .{io});
}
fn poll(io: Io) bool {
    while (true) {
        io.sleep(.fromMilliseconds(1), .awake) catch return false;
    }
}

comptime {
    _ = &Lease.isHeld;
    _ = &Table.get;
    _ = &Table.state;
    _ = &rearmed;
    _ = &passed;
    _ = &start;
}

// error
//
// :14:26: error: whatever l.mutex.lock returns comes back as `false`, error.Canceled included, as though the wait had finished, and the cancel is spent, since it is delivered once: a task that calls this in its loop runs on past it
// :28:26: error: whatever t.mutex.lock returns comes back as `null`, error.Canceled included, as though the wait had finished, and the cancel is spent, since it is delivered once: a task that calls this in its loop runs on past it
// :34:26: error: whatever t.mutex.lock returns comes back as `.stale`, error.Canceled included, as though the wait had finished, and the cancel is spent, since it is delivered once: a task that calls this in its loop runs on past it
