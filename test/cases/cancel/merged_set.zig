// An Io call whose every error is returned as another, in a function
// whose error set is a merge of sets known whole, none with
// error.Canceled (#425): `error{...} || Allocator.Error`, by a name or
// written in the signature, which is how most functions that allocate
// are declared. Not reported when a part of the merge may hold
// error.Canceled.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Merged = error{SpoolFailed} || Allocator.Error;

fn merged(file: Io.File, io: Io, bytes: []const u8, at: u64) Merged!void {
    file.writePositionalAll(io, bytes, at) catch return error.SpoolFailed;
}

fn written(file: Io.File, io: Io, bytes: []const u8, at: u64) (error{SpoolFailed} || Allocator.Error)!void {
    file.writePositionalAll(io, bytes, at) catch return error.SpoolFailed;
}

// Not reported: a part that holds error.Canceled, and one from elsewhere.
fn cancelable(file: Io.File, io: Io, bytes: []const u8, at: u64) (error{SpoolFailed} || Io.Cancelable)!void {
    file.writePositionalAll(io, bytes, at) catch return error.SpoolFailed;
}

fn elsewhere(file: Io.File, io: Io, bytes: []const u8, at: u64) (error{SpoolFailed} || Io.File.SeekError)!void {
    file.writePositionalAll(io, bytes, at) catch return error.SpoolFailed;
}

comptime {
    _ = &merged;
    _ = &written;
    _ = &cancelable;
    _ = &elsewhere;
    // Allocator.Error is OutOfMemory alone: the switch names every error.
    const e: Allocator.Error = error.OutOfMemory;
    switch (e) {
        error.OutOfMemory => {},
    }
}

// error
//
// :14:44: error: whatever file.writePositionalAll returns comes back as error.SpoolFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :18:44: error: whatever file.writePositionalAll returns comes back as error.SpoolFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
