const std = @import("std");
const Io = std.Io;

/// The cancel is armed again here, and the set has none.
fn Paths(comptime dir: []const u8) type {
    return struct {
        const Error = error{ NoHome, Unreadable };

        fn read(io: Io, name: []const u8) Error!usize {
            if (name.len == 0) return error.NoHome;
            const file = Io.Dir.cwd().openFile(io, dir ++ "/a", .{}) catch |err| {
                if (err == error.Canceled) io.recancel();
                return error.Unreadable;
            };
            defer file.close(io);
            return name.len;
        }
    };
}

const Home = Paths("home");

/// Nothing here shows the set but the switch, which names all of it.
fn size(io: Io, name: []const u8) error{TooLong}!usize {
    if (name.len > 100) return error.TooLong;
    return Home.read(io, name) catch |err| {
        switch (err) {
            error.NoHome => std.log.warn("no home", .{}),
            error.Unreadable => {},
        }
        return 0;
    };
}

const Beat = struct {
    const Error = error{Late};

    fn send(io: Io, late: bool) Beat.Error!void {
        io.sleep(.fromMilliseconds(1), .awake) catch io.recancel();
        if (late) return error.Late;
    }
};

/// Dropped in a task's loop, where no cancel is among what is dropped.
fn beats(io: Io) void {
    for (0..3) |i| Beat.send(io, i == 1) catch {};
}

pub fn main(init: std.process.Init) !void {
    var task = try init.io.concurrent(beats, .{init.io});
    task.await(init.io);
    std.debug.print("{d}\n", .{try size(init.io, "a")});
}

// compile
