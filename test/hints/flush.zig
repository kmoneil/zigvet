const std = @import("std");

fn greet(io: std.Io) !void {
    var buf: [256]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    try fw.interface.print("hello from greet\n", .{});
}

// hint
//
// -    try fw.interface.print("hello from greet\n", .{});
// +    try fw.interface.print("hello from greet\n", .{});
// +    try fw.interface.flush();
