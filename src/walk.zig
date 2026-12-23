//! Turns the path arguments into the list of files to check.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Appends what `arg`, relative to `base`, names to `files`: `arg` itself if
/// it is a file, whatever its extension, or every `.zig` file under it if it
/// is a directory, as `arg` joined with the path inside it. Hidden files
/// under it are not listed, and directories that are hidden or hold build
/// output or fetched packages are not walked into.
///
/// Each path is cleaned the way `std.fs.path.resolveAlloc` does it, on the
/// text alone: `.`, `..` and repeated separators collapse, and on Windows
/// every separator becomes `\`. So one file reached two ways, `zigvet .
/// src/a.zig`, is one string, and is checked and reported once. The
/// appended paths are allocated with `arena`.
///
/// Nothing that is one of `excludes`, or inside one, is listed or walked
/// into. They must be cleaned the same way.
///
/// A directory under `arg` that cannot be read is appended to `unread`,
/// and the walk goes on with the rest. Only `arg` itself is an error.
pub fn collect(
    arena: Allocator,
    io: Io,
    base: Io.Dir,
    arg: []const u8,
    excludes: []const []const u8,
    files: *std.ArrayList([]const u8),
    unread: *std.ArrayList(Unread),
) !void {
    const stat = try base.statFile(io, arg, .{});
    const root = try std.Io.Dir.path.resolveAlloc(arena, &.{arg});
    if (excluded(root, excludes)) return;
    if (stat.kind != .directory) {
        try files.append(arena, root);
        return;
    }
    var dir = try base.openDir(io, arg, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    // The directories the walker is in, `arg` first. One that fails while
    // it is read is left by the walker, which does not say which it was.
    var within: std.ArrayList([]const u8) = .empty;
    try within.append(arena, root);
    while (true) {
        const entry = walker.next(io) catch |err| {
            try unread.append(arena, try .of(within.items[walker.stack.items.len], err));
            continue;
        } orelse return;
        within.shrinkRetainingCapacity(walker.stack.items.len);
        if (!wanted(entry)) continue;
        const path = try std.Io.Dir.path.resolveAlloc(arena, &.{ arg, entry.path });
        if (excluded(path, excludes)) continue;
        if (entry.kind == .file) {
            try files.append(arena, path);
        } else if (walker.enter(io, entry)) {
            try within.append(arena, path);
        } else |err| try unread.append(arena, try .of(path, err));
    }
}

/// A directory that could not be read, and why.
pub const Unread = struct {
    path: []const u8,
    err: anyerror,

    /// Fails when `err` is that memory ran out, which ends the run.
    fn of(path: []const u8, err: anyerror) Allocator.Error!Unread {
        return if (err == error.OutOfMemory) error.OutOfMemory else .{ .path = path, .err = err };
    }
};

/// Whether `path` is one of `excludes`, or inside one.
fn excluded(path: []const u8, excludes: []const []const u8) bool {
    for (excludes) |exclude| {
        if (!std.mem.startsWith(u8, path, exclude)) continue;
        if (path.len == exclude.len or std.Io.Dir.path.isSep(path[exclude.len])) return true;
    }
    return false;
}

/// Sorts `files` and drops repeats, so output order is stable and a file
/// named twice is checked once.
pub fn sortUnique(files: *std.ArrayList([]const u8)) void {
    std.mem.sort([]const u8, files.items, {}, lessThan);
    var kept: usize = 0;
    for (files.items) |path| {
        if (kept > 0 and std.mem.eql(u8, files.items[kept - 1], path)) continue;
        files.items[kept] = path;
        kept += 1;
    }
    files.shrinkRetainingCapacity(kept);
}

/// Whether `entry` is a file to check or a directory to walk into.
fn wanted(entry: Io.Dir.Walker.Entry) bool {
    return switch (entry.kind) {
        .directory => !skipDir(entry.basename),
        .file => entry.basename[0] != '.' and std.mem.endsWith(u8, entry.basename, ".zig"),
        else => false,
    };
}

fn skipDir(name: []const u8) bool {
    return name[0] == '.' or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "zig-pkg") or
        std.mem.eql(u8, name, "zig-cache");
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "collect: .zig files under a directory, skipping build output and hidden files and dirs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "proj/a.zig",
        "proj/._a.zig",
        "proj/notes.txt",
        "proj/build.zig.zon",
        "proj/sub/b.zig",
        "proj/sub/.#b.zig",
        "proj/zig-out/c.zig",
        "proj/zig-pkg/d.zig",
        "proj/.zig-cache/e.zig",
        "proj/.git/f.zig",
    }) |sub_path| {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }

    var files: std.ArrayList([]const u8) = .empty;
    var unread: std.ArrayList(Unread) = .empty;
    try collect(arena, io, tmp.dir, "proj", &.{}, &files, &unread);
    try collect(arena, io, tmp.dir, "proj/notes.txt", &.{}, &files, &unread);
    // Named outright, a hidden file is still listed.
    try collect(arena, io, tmp.dir, "proj/sub/.#b.zig", &.{}, &files, &unread);
    try std.testing.expectEqual(0, unread.items.len);
    sortUnique(&files);

    try expectPaths(arena, &.{ "proj/a.zig", "proj/notes.txt", "proj/sub/.#b.zig", "proj/sub/b.zig" }, files.items);
}

test "collect: one file reached several ways is listed once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "proj/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/sub/b.zig", .data = "" });

    var files: std.ArrayList([]const u8) = .empty;
    // A leading `./`, a trailing separator, `/` where Windows uses `\`, and
    // a file both walked to and named.
    var unread: std.ArrayList(Unread) = .empty;
    try collect(arena, io, tmp.dir, "./proj/", &.{}, &files, &unread);
    try collect(arena, io, tmp.dir, "proj/a.zig", &.{}, &files, &unread);
    try collect(arena, io, tmp.dir, "proj", &.{}, &files, &unread);
    sortUnique(&files);

    try expectPaths(arena, &.{ "proj/a.zig", "proj/sub/b.zig" }, files.items);
}

/// `expected` is written with `/`; each is compared in the native form.
fn expectPaths(arena: Allocator, expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try std.testing.expectEqualStrings(try std.Io.Dir.path.resolveAlloc(arena, &.{want}), got);
    }
}

test "collect: a missing path is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: std.ArrayList([]const u8) = .empty;
    var unread: std.ArrayList(Unread) = .empty;
    try std.testing.expectError(
        error.FileNotFound,
        collect(std.testing.allocator, std.testing.io, tmp.dir, "nope", &.{}, &files, &unread),
    );
}

test "collect: a directory that cannot be read is named, and the rest walked (#466)" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "t/a", "t/b", "t/c", "t/d/locked", "t/d/open" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try arena.print("{s}/x.zig", .{dir}), .data = "" });
    }
    const locked = [_][]const u8{ "t/b", "t/d/locked" };
    // An access list a macOS checkout hands down lets its user in whatever
    // the mode.
    if (@import("builtin").target.os.tag == .macos) {
        const result = try std.process.run(arena, io, .{ .argv = &.{ "chmod", "-N", locked[0], locked[1] }, .cwd = .{ .dir = tmp.dir } });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }
    for (locked) |dir| try tmp.dir.setFilePermissions(io, dir, .fromMode(0), .{});
    defer for (locked) |dir| tmp.dir.setFilePermissions(io, dir, .fromMode(0o755), .{}) catch {};
    // Whoever runs the tests may read any directory, as root can.
    if (tmp.dir.openDir(io, "t/b", .{ .iterate = true })) |dir| {
        dir.close(io);
        return error.SkipZigTest;
    } else |_| {}

    var files: std.ArrayList([]const u8) = .empty;
    var unread: std.ArrayList(Unread) = .empty;
    try collect(arena, io, tmp.dir, "t", &.{}, &files, &unread);
    sortUnique(&files);
    try expectPaths(arena, &.{ "t/a/x.zig", "t/c/x.zig", "t/d/open/x.zig" }, files.items);

    var paths: std.ArrayList([]const u8) = .empty;
    for (unread.items) |u| {
        try std.testing.expectEqual(error.AccessDenied, u.err);
        try paths.append(arena, u.path);
    }
    sortUnique(&paths);
    try expectPaths(arena, &locked, paths.items);
}

test "collect: an excluded directory is not walked into, an excluded file not listed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "proj/a.zig",
        "proj/_tmp/wt/a.zig",
        "proj/_tmpfile.zig",
        "proj/gen/b.zig",
        "proj/gen/c.zig",
    }) |sub_path| {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }

    const excludes = [_][]const u8{
        try std.Io.Dir.path.resolveAlloc(arena, &.{"proj/_tmp"}),
        try std.Io.Dir.path.resolveAlloc(arena, &.{"proj/gen/c.zig"}),
    };
    var files: std.ArrayList([]const u8) = .empty;
    var unread: std.ArrayList(Unread) = .empty;
    try collect(arena, io, tmp.dir, "proj", &excludes, &files, &unread);
    // Named outright, an excluded file is still skipped.
    try collect(arena, io, tmp.dir, "proj/_tmp/wt/a.zig", &excludes, &files, &unread);
    sortUnique(&files);

    // `_tmpfile.zig` shares `_tmp`'s first letters but is not inside it.
    try expectPaths(arena, &.{ "proj/_tmpfile.zig", "proj/a.zig", "proj/gen/b.zig" }, files.items);
}
