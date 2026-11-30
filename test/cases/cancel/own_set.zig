// A call to a function of the file's own whose error set is written out
// without error.Canceled (#295): no cancel comes back through it, so
// returning another error in its place renames nothing. Reported still
// when the callee's set is inferred, and may hold error.Canceled.
const std = @import("std");

/// A connect of the program's own: its error set has no Canceled.
const ConnectError = error{ ConnectionRefused, ConnectionTimedOut };

fn connect(io: std.Io, port: u16) ConnectError!u32 {
    _ = io;
    if (port == 0) return error.ConnectionRefused;
    return port;
}

fn open(io: std.Io, port: u16) error{CannotOpen}!u32 {
    return connect(io, port) catch return error.CannotOpen;
}

/// The same with a wait inside, its set inferred: error.Canceled is in it.
fn dial(io: std.Io, port: u16) !u32 {
    try io.sleep(.fromMilliseconds(1), .awake);
    return port;
}

fn reach(io: std.Io, port: u16) error{CannotOpen}!u32 {
    return dial(io, port) catch return error.CannotOpen;
}

comptime {
    _ = &open;
    _ = &reach;
}

// error
//
// :27:27: error: whatever dial returns comes back as error.CannotOpen, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
