const std = @import("std");

fn count(io: std.Io, dir: std.Io.Dir, sub: []const u8) !usize {
    var d = try dir.openDir(io, sub, .{});
    defer d.close(io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(io)) |_| n += 1;
    return n;
}

// hint
//
// -    var d = try dir.openDir(io, sub, .{});
// +    var d = try dir.openDir(io, sub, .{ .iterate = true });
