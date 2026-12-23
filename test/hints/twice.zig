const std = @import("std");

fn replace(io: std.Io, dir: std.Io.Dir, data: []const u8) !void {
    const file = try dir.createFile(io, "new", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    file.close(io);
    try dir.rename("new", dir, "old", io);
}

// hint, in other words
//
// -    file.close(io);
