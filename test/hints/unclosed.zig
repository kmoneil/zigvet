const std = @import("std");

pub fn totalSize(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !u64 {
    var total: u64 = 0;
    for (names) |name| {
        const file = try dir.openFile(io, name, .{});
        total += try file.length(io);
    }
    return total;
}

// hint
//
// -        const file = try dir.openFile(io, name, .{});
// +        const file = try dir.openFile(io, name, .{});
// +        defer file.close(io);
