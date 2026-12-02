// A file opened into a local and never closed (#319): each turn of the
// loop leaks a descriptor, and a long enough list fails with
// `error.ProcessFdQuotaExceeded` at some later open. `inputs` is the shape
// of Zig 0.17.1's fuzzer loading its corpus, which panics past ten
// thousand inputs on macOS; `rootDir` a build tool's, opening `/` on each
// call to read an absolute path.
const std = @import("std");

pub fn totalSize(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !u64 {
    var total: u64 = 0;
    for (names) |name| {
        const file = try dir.openFile(io, name, .{});
        total += try file.length(io);
    }
    return total;
}

fn inputs(io: std.Io, dir: std.Io.Dir, buf: []u8) usize {
    var n: usize = 0;
    while (true) : (n += 1) {
        var name_buf: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{d}", .{n}) catch unreachable;
        const input_file = dir.openFile(io, name, .{}) catch |e| switch (e) {
            error.FileNotFound => break,
            else => std.debug.panic("failed to open input file '{s}': {t}", .{ name, e }),
        };
        var r = input_file.readerStreaming(io, &.{});
        r.interface.readSliceAll(buf) catch std.debug.panic("failed to read '{s}': {t}", .{ name, r.err.? });
    }
    return n;
}

fn rootDir(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const root_dir = try std.Io.Dir.openDirAbsolute(io, "/", .{});
    return root_dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
}

// Not reported: closed in a `defer`; returned; handed to a call that may
// keep it; and a file locked, as the lock lasts while it is open.
fn closed(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !u64 {
    var total: u64 = 0;
    for (names) |name| {
        const file = try dir.openFile(io, name, .{});
        defer file.close(io);
        total += try file.length(io);
    }
    return total;
}
fn returned(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    const file = try dir.openFile(io, "a", .{});
    errdefer file.close(io);
    if (try file.length(io) == 0) return error.Empty;
    return file;
}
fn handed(io: std.Io, dir: std.Io.Dir, files: *std.ArrayList(std.Io.File), gpa: std.mem.Allocator) !void {
    const file = try dir.openFile(io, "a", .{});
    try files.append(gpa, file);
}
fn locked(io: std.Io, dir: std.Io.Dir) !void {
    const file = try dir.createFile(io, "coverage", .{ .read = true, .truncate = false });
    if (!try file.tryLock(io, .exclusive)) try file.lock(io, .shared);
}

comptime {
    _ = &totalSize;
    _ = &inputs;
    _ = &rootDir;
    _ = &closed;
    _ = &returned;
    _ = &handed;
    _ = &locked;
}

// error
//
// :12:15: error: `file` is opened with `openFile` and never closed, returned, stored or handed on: each turn of the loop leaks a descriptor, and once enough are open an open fails with `error.ProcessFdQuotaExceeded`, far from here
// :23:15: error: `input_file` is opened with `openFile` and never closed, returned, stored or handed on: each turn of the loop leaks a descriptor, and once enough are open an open fails with `error.ProcessFdQuotaExceeded`, far from here
// :34:11: error: `root_dir` is opened with `openDirAbsolute` and never closed, returned, stored or handed on: each call leaks a descriptor, and once enough are open an open fails with `error.ProcessFdQuotaExceeded`, far from here
