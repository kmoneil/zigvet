// An Io call that is no wait, whose cancel comes back as something else
// from a function whose error set names error.Canceled (#524): as a value,
// and as another error. The signature promises the caller a cancel, and
// the one the call meets is told as "git did not run".
const std = @import("std");
const Io = std.Io;

pub fn files(io: Io, gpa: std.mem.Allocator) error{ Canceled, OutOfMemory }!?[]const u8 {
    const result = std.process.run(gpa, io, .{ .argv = &.{ "git", "ls-files" } }) catch return null;
    return result.stdout;
}

pub const SpoolError = error{SpoolFailed} || Io.Cancelable;

/// The cancel is let through at the first call, and not at the second.
pub fn append(file: Io.File, io: Io, bytes: []const u8) SpoolError!void {
    const at = file.length(io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.SpoolFailed,
    };
    file.writePositionalAll(io, bytes, at) catch return error.SpoolFailed;
}

// Not reported: the cancel armed again, for the next wait to return.
pub fn exists(io: Io, dir: Io.Dir, key: []const u8) error{ Canceled, InvalidKey }!bool {
    if (key.len == 0) return error.InvalidKey;
    dir.access(io, key, .{}) catch {
        io.recancel();
        return false;
    };
    return true;
}

comptime {
    _ = &files;
    _ = &append;
    _ = &exists;
}

// error
//
// :9:83: error: whatever std.process.run returns comes back as `null`, error.Canceled included, so a canceled task is answered as though the call had failed some other way, and the cancel is spent, since it is delivered once
// :21:44: error: whatever file.writePositionalAll returns comes back as error.SpoolFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
