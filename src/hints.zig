//! The hints under `test/hints/`, each tried: a sample its rule reports,
//! and the edit that does what the hint says. So that a hint is something
//! to write as it stands (#471), and whoever writes it is done with the
//! report (#472). A file is named for its rule (`race.zig`,
//! `race_unused.zig`), and ends with the edit, whole lines that the sample
//! has once and what they become:
//!
//!     // hint
//!     //
//!     // -    if (registry) |r| return r.hits > 0;
//!     // +    if (registry) |*r| return r.hits > 0;
//!
//! Of each, the sample is reported by its rule alone; the lines added hold
//! code the hint quotes, `...` in it standing for any, unless the heading
//! says `// hint, in other words`; nothing is reported after the edit; and
//! the compiler takes the sample and the result.
//!
//! Run by `zig build test`, which supplies the compiler's path and runs
//! from the repository root.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const test_options = @import("test_options");
const report = @import("report.zig");
const types = @import("types.zig");
const vet = @import("vet.zig");

const hints_dir = "test/hints";

/// The rules with no file here: unrun's hint names a test in another file.
const none: std.EnumSet(report.Rule) = .initOne(.unrun);

test "every rule's hint, done as it says, compiles and is the end of the report" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = try Io.Dir.cwd().openDir(io, hints_dir, .{ .iterate = true });
    defer dir.close(io);
    var samples: Compile = .{ .tmp = std.testing.tmpDir(.{}), .llvm = true };
    defer samples.tmp.cleanup();
    var results: Compile = .{ .tmp = std.testing.tmpDir(.{}), .llvm = false };
    defer results.tmp.cleanup();

    var tried = none;
    var ok = true;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const name = try arena.dupe(u8, entry.name);
        const text = try dir.readFileAllocOptions(io, name, arena, .limited(1 << 20), .of(u8), 0);
        const file = File.read(arena, name, text) catch |err| {
            std.debug.print("{s}/{s}: {t}\n", .{ hints_dir, name, err });
            ok = false;
            continue;
        };
        tried.insert(file.rule);
        if (!try file.holds(arena)) ok = false;
        try samples.add(arena, io, name, file.sample);
        try results.add(arena, io, name, file.result);
    }
    var missing = tried.complement().iterator();
    while (missing.next()) |rule| {
        std.debug.print("{t} has no hint tried in {s}\n", .{ rule, hints_dir });
        ok = false;
    }

    var group: Io.Group = .init;
    group.async(io, Compile.run, .{ &samples, io });
    group.async(io, Compile.run, .{ &results, io });
    try group.await(io);
    if (!try samples.accepted("a sample")) ok = false;
    if (!try results.accepted("what a hint gives")) ok = false;
    try std.testing.expect(ok);
}

const File = struct {
    name: []const u8,
    rule: report.Rule,
    sample: [:0]const u8,
    /// The lines the edits write.
    added: []const u8,
    /// Whether they do what the hint says in code of their own.
    reworded: bool,
    result: [:0]const u8,

    fn read(arena: Allocator, name: []const u8, text: []const u8) !File {
        const quoting = "\n// hint\n";
        const reworded = "\n// hint, in other words\n";
        const heading, const end = for ([_][]const u8{ quoting, reworded }) |heading| {
            if (std.mem.findLast(u8, text, heading)) |at| break .{ heading, at };
        } else return error.NoHintHeading;
        const stem = name[0 .. std.mem.findAny(u8, name, "_.") orelse name.len];
        const sample = try arena.dupeSentinel(u8, text[0..end], 0);
        var added: std.ArrayList(u8) = .empty;
        var result: []const u8 = sample;
        var edits = std.mem.splitSequence(u8, text[end + heading.len ..], "//\n");
        while (edits.next()) |edit| {
            if (edit.len == 0) continue;
            const old = try linesOf(arena, edit, "// -");
            const new = try linesOf(arena, edit, "// +");
            if (old.len == 0 or std.mem.count(u8, result, old) != 1) return error.EditIsNotInTheSampleOnce;
            result = try std.mem.replaceOwned(u8, arena, result, old, new);
            try added.appendSlice(arena, new);
        }
        return .{
            .name = name,
            .rule = std.meta.stringToEnum(report.Rule, stem) orelse return error.NoSuchRule,
            .sample = sample,
            .added = added.items,
            .reworded = heading.len == reworded.len,
            .result = try arena.dupeSentinel(u8, result, 0),
        };
    }

    /// The lines of `edit` that start with `mark`, without it.
    fn linesOf(arena: Allocator, edit: []const u8, mark: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, edit, '\n');
        while (lines.next()) |line| {
            const rest = std.mem.cutPrefix(u8, line, mark) orelse continue;
            try out.appendSlice(arena, rest);
            try out.append(arena, '\n');
        }
        return out.items;
    }

    /// Whether the sample is its rule's, the edit is what a hint of it
    /// says, and the result has nothing reported.
    fn holds(file: File, arena: Allocator) !bool {
        var reported = false;
        var follows = false;
        const findings = try findingsIn(arena, file.sample);
        for (findings) |finding| {
            if (!isOf(finding, file.rule)) continue;
            reported = true;
            if (try quotedIn(arena, finding.hint, file)) follows = true;
        }
        if (!reported or !(try file.only(arena, "the sample", file.sample, file.rule))) {
            std.debug.print("{s}: the sample is to be reported by {t} alone\n", .{ file.name, file.rule });
            return false;
        }
        if (!follows and !file.reworded) {
            std.debug.print("{s}: the lines added hold no code the hint quotes: {s}\n", .{ file.name, findings[0].hint });
            return false;
        }
        return file.only(arena, "the result", file.result, null);
    }

    /// Whether `source` has no finding but `rule`'s.
    fn only(file: File, arena: Allocator, what: []const u8, source: [:0]const u8, rule: ?report.Rule) !bool {
        var ok = true;
        for (try findingsIn(arena, source)) |finding| {
            if (rule) |r| if (isOf(finding, r)) continue;
            const at = report.location(source, finding.offset);
            var message: Io.Writer.Allocating = .init(arena);
            try report.writeMessage(&message.writer, finding);
            std.debug.print("{s}: {s}:{d}:{d}: {t}: {s}\n", .{ file.name, what, at.line + 1, at.column + 1, finding.detail, message.written() });
            ok = false;
        }
        return ok;
    }
};

fn isOf(finding: report.Finding, rule: report.Rule) bool {
    return std.mem.eql(u8, @tagName(finding.detail), @tagName(rule));
}

fn findingsIn(arena: Allocator, source: [:0]const u8) ![]const report.Finding {
    const tree = try arena.create(Ast);
    tree.* = try Ast.parse(arena, source, .{});
    if (tree.errors.len > 0) {
        std.debug.print("this does not parse:\n{s}\n", .{source});
        return error.DoesNotParse;
    }
    return vet.findings(arena, tree, .{});
}

/// Whether code that `hint` quotes, and the sample does not have, is in the
/// lines `file` adds; or it quotes none.
fn quotedIn(arena: Allocator, hint: []const u8, file: File) Allocator.Error!bool {
    const added = try oneSpaced(arena, file.added);
    const sample = try oneSpaced(arena, file.sample);
    var quotes = false;
    var parts = std.mem.splitScalar(u8, hint, '`');
    while (parts.next()) |_| {
        const code = try oneSpaced(arena, parts.next() orelse break);
        if (writes(sample, code)) continue;
        quotes = true;
        if (writes(added, code)) return true;
    }
    return !quotes;
}

/// Whether `text` has `code` in it, each `...` standing for anything.
fn writes(text: []const u8, code: []const u8) bool {
    var at: usize = 0;
    var pieces = std.mem.splitSequence(u8, code, "...");
    while (pieces.next()) |piece| {
        const wanted = std.mem.trim(u8, piece, " ");
        at = (std.mem.findPos(u8, text, at, wanted) orelse return false) + wanted.len;
    }
    return true;
}

/// `text` with each run of spaces and line breaks as one space.
fn oneSpaced(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \n");
    while (words.next()) |word| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
    }
    return out.items;
}

/// Files the compiler is to take, all in one run.
const Compile = struct {
    tmp: std.testing.TmpDir,
    /// Whether to compile with LLVM on every host: the sample of `tail` is
    /// what the other backends reject.
    llvm: bool,
    root: std.ArrayList(u8) = .empty,
    result: ?std.process.RunError!std.process.RunResult = null,

    /// Adds `source` as `name`, with each of its functions used.
    fn add(c: *Compile, arena: Allocator, io: Io, name: []const u8, source: [:0]const u8) !void {
        const tree = try Ast.parse(arena, source, .{});
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, source);
        try text.appendSlice(arena, "\ncomptime {\n");
        for (tree.rootDecls()) |member| {
            try useFn(arena, &text, &tree, "", member);
            const decl = tree.fullVarDecl(member) orelse continue;
            var buffer: [2]Node.Index = undefined;
            const container = tree.fullContainerDecl(&buffer, decl.ast.init_node.unwrap() orelse continue) orelse continue;
            const prefix = try arena.print("{s}.", .{tree.tokenSlice(decl.ast.mut_token + 1)});
            for (container.ast.members) |inner| try useFn(arena, &text, &tree, prefix, inner);
        }
        try text.appendSlice(arena, "}\n");
        try c.tmp.dir.writeFile(io, .{ .sub_path = name, .data = text.items });
        try c.root.print(arena, "comptime {{\n    _ = @import(\"{s}\");\n}}\n", .{name});
    }

    fn useFn(arena: Allocator, text: *std.ArrayList(u8), tree: *const Ast, prefix: []const u8, member: Node.Index) Allocator.Error!void {
        if (tree.nodeTag(member) != .fn_decl) return;
        try text.print(arena, "    _ = &{s}{s};\n", .{ prefix, types.fnName(tree, member) });
    }

    fn run(c: *Compile, io: Io) void {
        c.result = c.compile(io);
    }

    fn compile(c: *Compile, io: Io) std.process.RunError!std.process.RunResult {
        c.tmp.dir.writeFile(io, .{ .sub_path = "root.zig", .data = c.root.items }) catch return error.Unexpected;
        const argv: []const []const u8 = &.{ test_options.zig_exe, "test", "-fno-emit-bin", "root.zig", "-fllvm" };
        return std.process.run(std.testing.allocator, io, .{ .argv = argv[0 .. argv.len - @intFromBool(!c.llvm)], .cwd = .{ .dir = c.tmp.dir } });
    }

    fn accepted(c: *Compile, what: []const u8) !bool {
        const gpa = std.testing.allocator;
        const result = try c.result.?;
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        if (result.term.success()) return true;
        std.debug.print("the Zig compiler rejects {s}:\n{s}\n", .{ what, result.stderr });
        return false;
    }
};

test "a hint's code, `...` standing for anything, in the lines added" {
    try std.testing.expect(writes("defer w.flush() catch {};", "defer ... catch {};"));
    try std.testing.expect(!writes("w.flush() catch {};", "defer ... catch {};"));
    try std.testing.expect(!writes("catch {}; defer x", "defer ... catch"));
}
