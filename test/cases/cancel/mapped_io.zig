// Any Io call whose every error is returned as another, in a function
// whose error set is written out without error.Canceled (#271). The set
// promises the caller no cancel, so a canceled task is told the file was
// bad, or the roots unavailable, and a caller that stops on error.Canceled
// goes on.
const std = @import("std");
const Io = std.Io;

/// Canceled is one of readFileAlloc's errors, and the else turns it into
/// Bad.
fn load(io: Io, gpa: std.mem.Allocator) error{ OutOfMemory, Bad }![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, "roots.pem", gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Bad,
    };
}

fn reload(bundle: *std.crypto.Certificate.Bundle, gpa: std.mem.Allocator, io: Io, now: Io.Timestamp) error{ OutOfMemory, Unavailable }!void {
    bundle.rescan(gpa, io, now) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unavailable,
    };
}

// Not reported: error.Canceled let through by name, and a set the
// function infers, which the cancel joins.
fn passed(io: Io, gpa: std.mem.Allocator) (Io.Cancelable || error{ OutOfMemory, Bad })![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, "roots.pem", gpa, .unlimited) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Bad,
    };
}
fn inferred(io: Io, gpa: std.mem.Allocator) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, "roots.pem", gpa, .unlimited) catch return error.Bad;
}

comptime {
    _ = &load;
    _ = &reload;
    _ = &passed;
    _ = &inferred;
    // Canceled is one of readFileAlloc's errors.
    const E = @typeInfo(@typeInfo(@TypeOf(Io.Dir.readFileAlloc)).@"fn".return_type.?).error_union.error_set;
    const e: E = error.Canceled;
    _ = @errorName(e);
}

// error
//
// :12:73: error: whatever Io.Dir.cwd().readFileAlloc returns comes back as error.Bad, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :19:33: error: whatever bundle.rescan returns comes back as error.Unavailable, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
