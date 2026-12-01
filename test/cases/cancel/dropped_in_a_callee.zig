// In a function a task's loop calls, an Io call's `catch {}`: it takes the
// task's one error.Canceled and returns as though the wait had finished,
// so the loop runs on, and whoever canceled the task waits for the loop
// to end by itself (#305). #66's handler, `if (err == error.Canceled)
// return;`, does the same in more words.
const std = @import("std");
const Io = std.Io;

/// One turn's wait.
fn tick(io: Io) void {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}

fn worker(io: Io) void {
    var n: u32 = 0;
    while (n < 300) : (n += 1) tick(io);
}

const Janitor = struct {
    io: Io,
    dir: Io.Dir,
    swept: u32 = 0,

    fn run(j: *Janitor) void {
        while (true) {
            j.pause();
            j.sweep();
        }
    }

    // A method.
    fn pause(j: *Janitor) void {
        j.io.sleep(.fromMilliseconds(500), .awake) catch {};
    }

    // Reported once: a loop of the function's own is looked in as a
    // task's is. Not reported: a `defer`, where the function is leaving
    // anyway, and a call that is no Io call.
    fn sweep(j: *Janitor) void {
        defer j.dir.deleteFile(j.io, "sweep.lock") catch {};
        for (0..3) |_| {
            j.dir.deleteFile(j.io, "acks") catch {};
        }
        count(&j.swept) catch {};
    }
};

fn count(n: *u32) error{Overflow}!void {
    n.* = try std.math.add(u32, n.*, 1);
}

fn start(io: Io, j: *Janitor) !void {
    _ = try io.concurrent(worker, .{io});
    _ = try io.concurrent(Janitor.run, .{j});
}

comptime {
    _ = &start;
}

// error
//
// :11:44: error: `catch {}` drops what io.sleep returns, error.Canceled included, which is delivered once
// :33:52: error: `catch {}` drops what j.io.sleep returns, error.Canceled included, which is delivered once
// :42:44: error: `catch {}` drops what j.dir.deleteFile returns, error.Canceled included, which is delivered once
