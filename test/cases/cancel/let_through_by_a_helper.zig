// A handler that hands what it caught to a helper of the file's own under
// `try`, which returns a cancel as it is, so the value after it is for the
// other errors alone (#536). Reported still: a helper that drops the cancel,
// and one whose error is caught again.
const std = @import("std");
const Io = std.Io;

/// Cancelation goes up; any other error means the entry is skipped.
fn skipOrFail(err: anyerror) Io.Cancelable!void {
    return switch (err) {
        error.Canceled => error.Canceled,
        else => {},
    };
}

fn kindOf(io: Io, dir: Io.Dir, name: []const u8) Io.Cancelable!?Io.File.Kind {
    const st = dir.statFile(io, name, .{}) catch |err| {
        try skipOrFail(err);
        return null;
    };
    return st.kind;
}

const Walk = struct {
    skipped: usize = 0,

    const Error = error{ Canceled, OutOfMemory, Unreadable };

    /// Counts what is not there, and gives back any other error.
    fn skip(w: *Walk, err: Io.Dir.StatFileError) Io.Dir.StatFileError!void {
        if (err != error.FileNotFound and err != error.AccessDenied) return err;
        w.skipped += 1;
    }

    /// The same, but takes a cancel for one more file that is not there.
    fn skipAny(w: *Walk, err: Io.Dir.StatFileError) error{OutOfMemory}!void {
        switch (err) {
            error.SystemResources => return error.OutOfMemory,
            else => w.skipped += 1,
        }
    }

    fn sizeOf(w: *Walk, io: Io, dir: Io.Dir, name: []const u8) Io.Dir.StatFileError!?u64 {
        const st = dir.statFile(io, name, .{}) catch |err| {
            try w.skip(err);
            return null;
        };
        return st.size;
    }

    fn lost(w: *Walk, io: Io, dir: Io.Dir, name: []const u8) Error!?u64 {
        const st = dir.statFile(io, name, .{}) catch |err| {
            try w.skipAny(err);
            return null;
        };
        return st.size;
    }
};

fn caughtAgain(io: Io, dir: Io.Dir, name: []const u8) Io.Cancelable!?u64 {
    const st = dir.statFile(io, name, .{}) catch |err| {
        skipOrFail(err) catch {};
        return null;
    };
    return st.size;
}

test "a canceled stat is passed up, not answered with null" {
    const Canceled = struct {
        fn statFile(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            return error.Canceled;
        }
    };
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirStatFile = &Canceled.statFile;
    io.vtable = &vtable;
    var walk: Walk = .{};
    try std.testing.expectError(error.Canceled, kindOf(io, .cwd(), "x"));
    try std.testing.expectError(error.Canceled, walk.sizeOf(io, .cwd(), "x"));
    try std.testing.expectEqual(null, try walk.lost(io, .cwd(), "x"));
    try std.testing.expectEqual(null, try caughtAgain(io, .cwd(), "x"));
}

comptime {
    _ = &kindOf;
    _ = &Walk.sizeOf;
    _ = &Walk.lost;
    _ = &caughtAgain;
}

// error
//
// :52:48: error: whatever dir.statFile returns comes back as `null`, error.Canceled included, so a canceled task is answered as though the call had failed some other way, and the cancel is spent, since it is delivered once
// :61:44: error: whatever dir.statFile returns comes back as `null`, error.Canceled included, so a canceled task is answered as though the call had failed some other way, and the cancel is spent, since it is delivered once
