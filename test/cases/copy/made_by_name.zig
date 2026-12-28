// A writer interface copied out of a local that one of the file's own
// functions made, called by its name (#552). What the function is declared
// to return says what the local is, as when it is called through its type.
const std = @import("std");
const Io = std.Io;

fn open(file: Io.File, io: Io, buffer: []u8) Io.File.Writer {
    return file.writerStreaming(io, buffer);
}

fn write(file: Io.File, io: Io, buffer: []u8) !void {
    const a = open(file, io, buffer);
    var w = a.interface;
    try w.writeAll("hello");
    try w.flush();
}

// Not reported: the interface where it is, and one a function of the
// file's own gives as a pointer, which copies fine.
fn writeInPlace(file: Io.File, io: Io, buffer: []u8) !void {
    var a = open(file, io, buffer);
    const w = &a.interface;
    try w.writeAll("hello");
    try w.flush();
}

const Held = struct { interface: *Io.Writer };

fn hold(w: *Io.Writer) Held {
    return .{ .interface = w };
}

fn writeHeld(out: *Io.Writer) !void {
    const held = hold(out);
    const w = held.interface;
    try w.writeAll("hello");
}

comptime {
    _ = &write;
    _ = &writeInPlace;
    _ = &writeHeld;
}

// error
//
// :13:13: error: copies `a.interface`, whose methods find `a` from its address: the copy's first flush or refill reads what sits next to it as `a`
