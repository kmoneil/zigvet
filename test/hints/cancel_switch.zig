const std = @import("std");

fn sizes(io: std.Io, dir: std.Io.Dir, names: []const []const u8) std.Io.Cancelable!void {
    for (names) |name| {
        _ = dir.statFile(io, name, .{}) catch continue;
    }
}

fn start(io: std.Io, group: *std.Io.Group, dir: std.Io.Dir, names: []const []const u8) void {
    group.async(io, sizes, .{ io, dir, names });
}

// hint
//
// -        _ = dir.statFile(io, name, .{}) catch continue;
// +        _ = dir.statFile(io, name, .{}) catch |err| switch (err) { error.Canceled => |e| return e, else => {} };
