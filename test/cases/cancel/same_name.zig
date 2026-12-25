// A function is handed to a call by what it is, and not by its name (#534):
// neither a test's helper named after `size`, nor a field named as `len` is,
// makes a task or a callback of it.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The size of a file, or null when there is none.
fn size(io: Io) error{OutOfMemory}!?u64 {
    var dir = Io.Dir.cwd().openDir(io, "x", .{}) catch return null;
    defer dir.close(io);
    return 1;
}

test "size leaks nothing" {
    const run = struct {
        fn size(gpa: Allocator) !void {
            gpa.free(try gpa.alloc(u8, 1));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run.size, .{});
}

const Table = struct {
    mutex: Io.Mutex = .init,
    rows: usize = 0,

    fn len(t: *Table, io: Io) usize {
        t.mutex.lock(io) catch return 0;
        defer t.mutex.unlock(io);
        return t.rows;
    }
};

fn blank(gpa: Allocator, len: usize) ![]u8 {
    return gpa.alloc(u8, len);
}

/// A line for the file's name, padded to `len`.
const Line = struct { len: usize };

fn padded(gpa: Allocator, line: Line) ![]u8 {
    return blank(gpa, line.len);
}

fn Ticker(comptime milliseconds: u32) type {
    return struct {
        // Not reported: `start` hands it to `concurrent`, by a path that
        // does not show which function it is.
        fn tick(io: Io) bool {
            io.sleep(.fromMilliseconds(milliseconds), .awake) catch return false;
            return true;
        }
    };
}

fn start(io: Io) Io.ConcurrentError!Io.Future(bool) {
    return io.concurrent(Ticker(5).tick, .{io});
}

comptime {
    _ = &size;
    _ = &Table.len;
    _ = &padded;
    _ = &start;
}

// error
//
// :10:50: error: whatever Io.Dir.cwd().openDir returns comes back as `null`, error.Canceled included, so a canceled task is answered as though the call had failed some other way, and the cancel is spent, since it is delivered once
// :29:26: error: whatever t.mutex.lock returns comes back as `0`, error.Canceled included, as though the wait had finished, and the cancel is spent, since it is delivered once: a task that calls this in its loop runs on past it
