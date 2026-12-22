// An Io call that is no wait, its error answered with a value (#428), in
// a function whose error set is written out without error.Canceled: a
// canceled task is told "no such key", and the cancel is spent. By a
// `catch`, and by the `else |_|` of an `if` on the call.
const std = @import("std");
const Io = std.Io;

pub const KeyError = error{InvalidKey};

pub fn exists(io: Io, dir: Io.Dir, key: []const u8) KeyError!bool {
    if (key.len == 0) return error.InvalidKey;
    dir.access(io, key, .{}) catch return false;
    return true;
}

pub fn held(io: Io, dir: Io.Dir, key: []const u8) KeyError!bool {
    if (key.len == 0) return error.InvalidKey;
    if (dir.access(io, key, .{})) {
        return true;
    } else |_| {
        return false;
    }
}

// Not reported: the cancel let through, and a function that writes no
// error set, where nothing says which errors it has.
pub fn kept(io: Io, dir: Io.Dir, key: []const u8) (KeyError || Io.Cancelable)!bool {
    if (key.len == 0) return error.InvalidKey;
    dir.access(io, key, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    };
    return true;
}

pub fn there(io: Io, dir: Io.Dir, key: []const u8) bool {
    dir.access(io, key, .{}) catch return false;
    return true;
}

comptime {
    _ = &exists;
    _ = &held;
    _ = &kept;
    _ = &there;
}

// error
//
// :12:30: error: whatever dir.access returns comes back as `false`, error.Canceled included, so a canceled task is answered as though the call had failed some other way, and the cancel is spent, since it is delivered once
// :20:7: error: whatever dir.access returns comes back as `false`, error.Canceled included, so a canceled task is answered as though the call had failed some other way, and the cancel is spent, since it is delivered once
