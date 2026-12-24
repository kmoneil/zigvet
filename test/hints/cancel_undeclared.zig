const std = @import("std");

fn exists(io: std.Io, dir: std.Io.Dir, key: []const u8) error{InvalidKey}!bool {
    if (key.len == 0) return error.InvalidKey;
    dir.access(io, key, .{}) catch return false;
    return true;
}

// hint
//
// -fn exists(io: std.Io, dir: std.Io.Dir, key: []const u8) error{InvalidKey}!bool {
// -    if (key.len == 0) return error.InvalidKey;
// -    dir.access(io, key, .{}) catch return false;
// +fn exists(io: std.Io, dir: std.Io.Dir, key: []const u8) error{ Canceled, InvalidKey }!bool {
// +    if (key.len == 0) return error.InvalidKey;
// +    dir.access(io, key, .{}) catch |err| switch (err) { error.Canceled => |e| return e, else => return false };
