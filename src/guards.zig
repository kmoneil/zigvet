//! The guards under `test/guards/`, which `scripts/guardcheck.sh` checks,
//! name exact lines of the source: each is a label and the edit that takes
//! one guard away, `-` for the lines that are there and `+` for what
//! replaces them. A change that rewords one of those lines leaves a guard
//! that no longer applies, so one no test is shown to hold, and nothing
//! said so until the script was next run on that rule (#447, #328).
//!
//! This is the cheap half of the script: every guard's `-` lines are in
//! the file it names, exactly once. That the edit still builds, and that
//! a test fails with the guard gone, stay with the script, which runs the
//! tests once for each guard. And that every rule has such a file, so a
//! new one comes with its guards listed (#505).
//!
//! Run by `zig build test`, from the repository root. The script leaves
//! the first test below out of its count by name, since that test fails
//! under every guard's edit: rename it there too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const report = @import("report.zig");

const guards_dir = "test/guards";

/// A guard of a guards file: what it is called, the file it edits, and
/// the lines of that file its edit takes away.
const Guard = struct {
    label: []const u8,
    file: []const u8,
    lines: []const []const u8,
};

const ParseError = error{
    /// A `==` line with no `file` line above it.
    GuardBeforeFile,
    /// A `-` or `+` line with no `==` line above it.
    EditBeforeGuard,
    /// A line that is not a comment, `file`, `==`, `-` or `+`.
    UnknownLine,
} || Allocator.Error;

/// The guards `text` lists, read as the script reads them: a `file` line
/// names the file the guards after it edit, `==` starts a guard, `-` and
/// `+` lines are its edit, and a `#` line or an empty one is skipped.
fn parse(arena: Allocator, text: []const u8) ParseError![]const Guard {
    var guards: std.ArrayList(Guard) = .empty;
    var file: ?[]const u8 = null;
    var open: ?Guard = null;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '-' or line[0] == '+') {
            if (open == null) return error.EditBeforeGuard;
            if (line[0] == '-') try lines.append(arena, line[1..]);
            continue;
        }
        const names_file = std.mem.startsWith(u8, line, "file ");
        if (!names_file and !std.mem.startsWith(u8, line, "== ")) return error.UnknownLine;
        if (open) |guard| try guards.append(arena, .{ .label = guard.label, .file = guard.file, .lines = try lines.toOwnedSlice(arena) });
        open = null;
        if (names_file) {
            file = line["file ".len..];
            continue;
        }
        open = .{ .label = line["== ".len..], .file = file orelse return error.GuardBeforeFile, .lines = &.{} };
    }
    if (open) |guard| try guards.append(arena, .{ .label = guard.label, .file = guard.file, .lines = lines.items });
    return guards.items;
}

/// `text` as its lines, a `\r` before a newline left out: a checkout on
/// Windows may have them.
fn linesOf(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));
    return lines.items;
}

/// How many times `lines` are in `source`, whole lines one after another.
/// None for no lines: an edit that takes nothing away is no guard.
fn count(source: []const []const u8, lines: []const []const u8) usize {
    if (lines.len == 0 or lines.len > source.len) return 0;
    var found: usize = 0;
    for (0..source.len - lines.len + 1) |start| {
        for (lines, source[start..][0..lines.len]) |want, have| {
            if (!std.mem.eql(u8, want, have)) break;
        } else found += 1;
    }
    return found;
}

test "every guard's lines are in the file it names, once (#447)" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = try Io.Dir.cwd().openDir(io, guards_dir, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".txt")) continue;
        try names.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    try std.testing.expect(names.items.len > 0);

    // Each source file is read once, however many guards name it.
    var sources: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    var wrong: usize = 0;
    for (names.items) |name| {
        const text = try dir.readFileAllocOptions(io, name, arena, .limited(1 << 20), .of(u8), 0);
        const guards = parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                std.debug.print("{s}/{s}: {t}\n", .{ guards_dir, name, err });
                wrong += 1;
                continue;
            },
        };
        for (guards) |guard| {
            const entry = try sources.getOrPut(arena, guard.file);
            if (!entry.found_existing) {
                const source = Io.Dir.cwd().readFileAllocOptions(io, guard.file, arena, .limited(16 << 20), .of(u8), 0) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    else => "",
                };
                entry.value_ptr.* = try linesOf(arena, source);
            }
            const found = count(entry.value_ptr.*, guard.lines);
            if (found == 1) continue;
            std.debug.print("{s}/{s}: '{s}': its `-` lines are in {s} {d} times, not once\n", .{ guards_dir, name, guard.label, guard.file, found });
            wrong += 1;
        }
    }
    try std.testing.expectEqual(0, wrong);
}

test "every rule has a guards file, and a guard in it (#505)" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ok = true;
    for (std.enums.values(report.Rule)) |rule| {
        const path = try arena.print("{s}/{t}.txt", .{ guards_dir, rule });
        const text = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(1 << 20), .of(u8), 0) catch |err| switch (err) {
            error.FileNotFound => "",
            else => |e| return e,
        };
        if ((try parse(arena, text)).len > 0) continue;
        std.debug.print("{t} has no guards in {s}: list what keeps a report out, each with the edit that takes it away\n", .{ rule, path });
        ok = false;
    }
    try std.testing.expect(ok);
}

test "a guards file is read as the script reads it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guards = try parse(arena,
        \\# A rule's guards.
        \\file src/a.zig
        \\
        \\== one line
        \\-    if (a) return;
        \\+    if (false and a) return;
        \\== two lines, taken away for one
        \\-    if (b) {
        \\-        c = true;
        \\+    if (b) {
        \\
        \\file src/b.zig
        \\== in another file
        \\-return;
        \\
    );
    try std.testing.expectEqual(3, guards.len);
    try std.testing.expectEqualStrings("one line", guards[0].label);
    try std.testing.expectEqualStrings("src/a.zig", guards[0].file);
    try std.testing.expectEqual(1, guards[0].lines.len);
    try std.testing.expectEqualStrings("    if (a) return;", guards[0].lines[0]);
    try std.testing.expectEqual(2, guards[1].lines.len);
    try std.testing.expectEqualStrings("        c = true;", guards[1].lines[1]);
    try std.testing.expectEqualStrings("src/b.zig", guards[2].file);
    try std.testing.expectEqualStrings("return;", guards[2].lines[0]);

    try std.testing.expectError(error.GuardBeforeFile, parse(arena, "== a guard\n-x\n"));
    try std.testing.expectError(error.EditBeforeGuard, parse(arena, "file src/a.zig\n-x\n"));
    try std.testing.expectError(error.UnknownLine, parse(arena, "file src/a.zig\n== a guard\nx\n"));
    // A file's last guard, with no newline after it, and one with `\r`.
    const last = try parse(arena, "file src/a.zig\r\n== a guard\r\n-x\r\n+y");
    try std.testing.expectEqual(1, last.len);
    try std.testing.expectEqualStrings("a guard", last[0].label);
    try std.testing.expectEqualStrings("x", last[0].lines[0]);
}

test "a guard's lines are counted as whole lines, one after another" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try linesOf(arena, "a\r\n    b\n    c\na\n    b\n    d\n");
    try std.testing.expectEqual(2, count(source, &.{"a"}));
    try std.testing.expectEqual(2, count(source, &.{ "a", "    b" }));
    try std.testing.expectEqual(1, count(source, &.{ "a", "    b", "    c" }));
    try std.testing.expectEqual(1, count(source, &.{"    d"}));
    // Not part of a line, not lines apart, and not no lines at all.
    try std.testing.expectEqual(0, count(source, &.{"b"}));
    try std.testing.expectEqual(0, count(source, &.{ "a", "    c" }));
    try std.testing.expectEqual(0, count(source, &.{}));
    try std.testing.expectEqual(0, count(source[0..1], &.{ "a", "    b" }));
}
