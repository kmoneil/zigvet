// A buffered writer flushed on one way out of its function and not on
// another (#424): the `return 1;` leaves with the FAIL line, and the line
// before it, still in the buffer.
const std = @import("std");

fn bad() bool {
    return true;
}

pub fn doctor(init: std.process.Init) !u8 {
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const w = &out.interface;
    try w.print("ok    checked\n", .{});
    if (bad()) {
        try w.print("FAIL  this line is never written\n", .{});
        return 1;
    }
    try w.flush();
    return 0;
}

// Not reported: a flush in a `defer` covers every way out.
pub fn doctorDeferred(init: std.process.Init) !u8 {
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const w = &out.interface;
    defer w.flush() catch {};
    try w.print("ok    checked\n", .{});
    if (bad()) {
        try w.print("FAIL  this line is written\n", .{});
        return 1;
    }
    return 0;
}

comptime {
    _ = &doctor;
    _ = &doctorDeferred;
}

// error
//
// :17:9: error: this `return` leaves with what was written through 'out' still in `&buf`: `w.flush()` is on another way out, and the last of it is never written
