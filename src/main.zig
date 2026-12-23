//! The `zigvet` command: reports code the Zig compiler accepts in every
//! build mode that is almost certainly wrong.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const build_options = @import("build_options");
const test_options = @import("test_options");
const depth = @import("depth.zig");
const hoard = @import("hoard.zig");
const narrow = @import("narrow.zig");
const orphan = @import("orphan.zig");
const report = @import("report.zig");
const skill = @import("skill.zig");
// Named for the rule, apart from the skill part a test reads.
const twice_rule = @import("twice.zig");
const unrun = @import("unrun.zig");
const unset = @import("unset.zig");
const vet = @import("vet.zig");
const walk = @import("walk.zig");

const usage =
    \\Usage: zigvet [--exclude <path>]... [--format <format>] [--summary] <path>...
    \\       zigvet skill [<rule>... | --all | --install <dir>]
    \\       zigvet --version | --help
    \\
    \\Checks each file named, and every .zig file under each directory named,
    \\for code the Zig compiler accepts that is almost certainly wrong.
    \\Hidden files and directories, zig-out and zig-pkg are skipped.
    \\
    \\  --exclude <path>  Skip this file or directory, named as zigvet prints
    \\                    paths: relative to the current directory. May be
    \\                    given more than once.
    \\  --format <format> How to write reports: text (the default), github
    \\                    (GitHub Actions annotations) or json.
    \\  --summary         Then say on stderr how many files were checked and
    \\                    what each rule reported.
    \\
    \\zigvet skill prints what an AI agent needs to work with zigvet: the
    \\loop, each rule in a line, how to add it to a build, and what to do
    \\with a finding that looks wrong. zigvet skill <rule> prints that
    \\rule's part: what it catches, an example and its fix. --all prints
    \\the whole guide. --install <dir> writes <dir>/zigvet/SKILL.md, which
    \\has the agent run zigvet skill, so it is never out of date. To check
    \\a directory named skill, name it ./skill.
    \\
    \\Exit status: 0 if nothing was reported, 1 if a finding or parse error
    \\was, 2 on a usage error or a path that could not be read or holds no
    \\.zig file to check.
    \\
;

/// `Ast` offsets are 32-bit.
const max_source_bytes = std.math.maxInt(u32);

/// What the rules that read across files learn of every file checked,
/// read before any file is reported: unrun asks which files the tests
/// reach, and hoard which wrappers around the fuzz call the files declare.
/// A file it cannot parse here is taken to be reached, with every file its
/// text names, and one it cannot read may import anything.
const Survey = struct {
    summaries: []unrun.Summary,
    fuzz_wrappers: [][]const hoard.Wrapper,
    /// For hoard: the functions each file declares that keep memory they
    /// take from an allocator they are handed. Read only when a file of
    /// the run fuzzes.
    keepers: ?[][]const hoard.Keeper,
    /// For twice: the functions each file declares that a release written
    /// in another may lead to.
    functions: [][]const twice_rule.Fn,
    /// For orphan: what each file's functions take whatever happens, that
    /// a call written in another may hand them.
    takers: [][]const orphan.Taker,
    /// For narrow: the parameters of an unsigned integer type each file's
    /// functions declare, that a call written in another may widen a sum to.
    parameters: [][]const narrow.Param,
    /// For narrow: the fields of an unsigned integer type each file's
    /// structs declare, that an initializer written in another may widen
    /// a sum to.
    fields: [][]const narrow.Field,
    /// For unset: the functions each file declares that fill what a
    /// parameter points at, in a loop an error can leave part way.
    fillers: [][]const unset.Filler,
    /// Whether any file declares a wrapper: most runs have none, and
    /// hoard then has no call to look for.
    wraps: bool,
    /// Which file a name leads to.
    resolver: unrun.Resolver,

    /// `sources` holds the text of each of `paths`, and `walked` the paths
    /// found under a directory given; the others were named by themselves.
    fn read(gpa: std.mem.Allocator, arena: std.mem.Allocator, paths: []const []const u8, sources: []const Source, walked: *const Walked) !Survey {
        const summaries = try arena.alloc(unrun.Summary, paths.len);
        const fuzz_wrappers = try arena.alloc([]const hoard.Wrapper, paths.len);
        const fuzzed = for (sources) |source| {
            if (source == .text and hoard.fuzzes(source.text)) break true;
        } else false;
        const keepers = try arena.alloc([]const hoard.Keeper, paths.len);
        @memset(keepers, &.{});
        const functions = try arena.alloc([]const twice_rule.Fn, paths.len);
        const takers = try arena.alloc([]const orphan.Taker, paths.len);
        const parameters = try arena.alloc([]const narrow.Param, paths.len);
        const fields = try arena.alloc([]const narrow.Field, paths.len);
        const fillers = try arena.alloc([]const unset.Filler, paths.len);
        @memset(fillers, &.{});
        var any = false;
        for (paths, sources, summaries, fuzz_wrappers, keepers, functions, takers, parameters, fields, fillers) |path, source, *summary, *wrappers, *keeping, *declared, *taking, *params, *held, *filling| {
            summary.* = try unrun.unparsed(arena, path, null);
            defer summary.named = !walked.contains(path);
            wrappers.* = &.{};
            declared.* = &.{};
            taking.* = &.{};
            params.* = &.{};
            held.* = &.{};
            const text = switch (source) {
                .text => |text| text,
                .failed => continue,
            };
            var tree = switch (try depth.parse(gpa, text)) {
                .tree => |tree| tree,
                // The run says so when it comes to the file.
                .too_deep => {
                    summary.* = try unrun.unparsed(arena, path, text);
                    continue;
                },
            };
            defer tree.deinit(gpa);
            summary.* = try unrun.summarize(gpa, arena, path, &tree);
            wrappers.* = try hoard.wrappers(arena, &tree);
            if (fuzzed) keeping.* = try hoard.keepers(gpa, arena, &tree);
            if (tree.errors.len == 0) declared.* = try twice_rule.functions(gpa, arena, &tree);
            taking.* = try orphan.takers(gpa, arena, &tree);
            params.* = try narrow.parameters(arena, &tree);
            held.* = try narrow.fields(arena, &tree);
            filling.* = try unset.fillers(arena, &tree);
            any = any or wrappers.len > 0;
        }
        return .{
            .summaries = summaries,
            .fuzz_wrappers = fuzz_wrappers,
            .keepers = if (fuzzed) keepers else null,
            .functions = functions,
            .takers = takers,
            .parameters = parameters,
            .fields = fields,
            .fillers = fillers,
            .wraps = any,
            .resolver = try .init(arena, summaries),
        };
    }

    /// What file `f` is checked with, `found` being unrun's finding in it.
    fn across(s: *Survey, f: usize, found: []const report.Finding) vet.Across {
        return .{
            .extra = found,
            .wrapped = if (s.wraps) .{ .wrappers = s.fuzz_wrappers, .resolver = &s.resolver, .file = f } else null,
            .keepers = if (s.keepers) |keepers| .{ .keepers = keepers, .resolver = &s.resolver, .file = f } else null,
            .elsewhere = .{ .functions = s.functions, .resolver = &s.resolver, .file = f },
            .takers = .{ .takers = s.takers, .resolver = &s.resolver, .file = f },
            .parameters = .{ .params = s.parameters, .fields = s.fields, .resolver = &s.resolver, .file = f },
            .fillers = .{ .fillers = s.fillers, .resolver = &s.resolver, .file = f },
        };
    }
};

/// What reading a file gave. Each is read once, before any is checked: a
/// pipe has nothing left to give a second time (#456), and a file saved
/// while zigvet runs would be another text than the one surveyed.
const Source = union(enum) {
    text: [:0]const u8,
    /// Why it could not be read. The run says so when it comes to the file.
    failed: anyerror,

    /// Reads `paths`, relative to `cwd`. The texts are owned by `gpa`.
    fn readAll(gpa: std.mem.Allocator, io: Io, cwd: Io.Dir, paths: []const []const u8) std.mem.Allocator.Error![]Source {
        const sources = try gpa.alloc(Source, paths.len);
        var read: usize = 0;
        errdefer freeAll(gpa, sources, read);
        for (paths, sources) |path, *source| {
            source.* = if (cwd.readFileAllocOptions(io, path, gpa, .limited(max_source_bytes), .of(u8), 0)) |text| .{ .text = text } else |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => .{ .failed = err },
            };
            read += 1;
        }
        return sources;
    }

    /// Frees the first `read` of `sources`, and the list.
    fn freeAll(gpa: std.mem.Allocator, sources: []Source, read: usize) void {
        for (sources[0..read]) |source| switch (source) {
            .text => |text| gpa.free(text),
            .failed => {},
        };
        gpa.free(sources);
    }
};

/// The files found under a directory given on the command line.
const Walked = std.StringHashMapUnmanaged(void);

/// Records in `walked` what path argument `arg` listed, `added`, when it
/// is a directory. A file lists itself alone, cleaned as `walk.collect`
/// cleans it, and is left out: what refers to it may not have been given.
fn noteWalked(arena: std.mem.Allocator, walked: *Walked, arg: []const u8, added: []const []const u8) std.mem.Allocator.Error!void {
    if (added.len == 1 and std.mem.eql(u8, added[0], try std.Io.Dir.path.resolveAlloc(arena, &.{arg}))) return;
    for (added) |path| try walked.put(arena, path, {});
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    // Streaming: a positional writer writes a file stdout is redirected to
    // from byte 0, over what it held and under what is written after (#7).
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;

    const args = (try init.minimal.args.toSlice(arena))[1..];
    const run = switch (try parseArgs(arena, args)) {
        .run => |run| run,
        else => |command| return answer(arena, io, out, command),
    };

    const cwd = Io.Dir.cwd();
    var unreadable = false;
    var files: std.ArrayList([]const u8) = .empty;
    var walked: Walked = .empty;
    for (run.paths) |arg| {
        const before = files.items.len;
        var unread: std.ArrayList(walk.Unread) = .empty;
        walk.collect(arena, io, cwd, arg, run.excludes, &files, &unread) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                std.debug.print("zigvet: {s}: {t}\n", .{ arg, err });
                unreadable = true;
                continue;
            },
        };
        for (unread.items) |dir| std.debug.print("zigvet: {s}: {t}\n", .{ dir.path, dir.err });
        // Checking nothing would read exactly like a clean run (#13).
        if (unread.items.len > 0) {
            unreadable = true;
        } else if (files.items.len == before) {
            std.debug.print("zigvet: {s}: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)\n", .{arg});
            unreadable = true;
        }
        try noteWalked(arena, &walked, arg, files.items[before..]);
    }
    walk.sortUnique(&files);

    const sources = try Source.readAll(gpa, io, cwd, files.items);
    defer Source.freeAll(gpa, sources, sources.len);
    var survey: Survey = try .read(gpa, arena, files.items, sources, &walked);
    const unrun_found = try survey.resolver.check();

    var reports: report.Out = .init(gpa, out, run.format);
    defer reports.deinit();
    try reports.begin();
    var reported: usize = 0;
    var checked: usize = 0;
    for (files.items, sources, unrun_found, 0..) |path, source, found, f| {
        const text = switch (source) {
            .text => |text| text,
            .failed => |err| {
                std.debug.print("zigvet: {s}: {t}\n", .{ path, err });
                unreadable = true;
                continue;
            },
        };
        if (try vetFile(gpa, path, text, survey.across(f, found), &reports)) |count| {
            reported += count;
            checked += 1;
        } else unreadable = true;
    }
    try reports.end();
    try out.flush();
    // A clean run is silent, as `zig fmt --check` is, so a lint step in a
    // build prints nothing; asked, say what was looked at (#46).
    if (run.summary) std.debug.print("zigvet: checked {d} file{s}, {f}\n", .{ checked, if (checked == 1) "" else "s", reports.tally });

    if (unreadable) return 2;
    return @intFromBool(reported > 0);
}

/// Checks one file and returns how many reports it wrote. Null for a file
/// nested too deep to parse, which it names on stderr as one not checked:
/// the parser and the rules' walks are recursive, and such a file would
/// end the run on a stack overflow, the files after it unread (#448).
fn vetFile(gpa: std.mem.Allocator, path: []const u8, source: [:0]const u8, across: vet.Across, reports: *report.Out) !?usize {
    var tree = switch (try depth.parse(gpa, source)) {
        .tree => |tree| tree,
        .too_deep => |offset| {
            const loc = report.location(source, offset);
            std.debug.print("zigvet: {s}:{d}:{d}: nested too deep here to check, past {d} (an open bracket counts for {d}, an operator or a keyword for 1): not checked\n", .{ path, loc.line + 1, loc.column + 1, depth.limit, depth.bracket });
            return null;
        },
    };
    defer tree.deinit(gpa);
    return try vet.vetTree(gpa, path, &tree, across, reports);
}

/// A command that is not a run: the usage, the version, the skill, or why
/// the command line cannot be run. Returns the exit status.
fn answer(arena: std.mem.Allocator, io: Io, out: *Io.Writer, command: Command) !u8 {
    switch (command) {
        .run => unreachable,
        .help => try out.writeAll(usage),
        .version => try out.print("zigvet {s}\n", .{build_options.version}),
        .skill => |what| return printSkill(arena, io, out, what),
        .usage_error => |message| {
            if (message.len > 0) std.debug.print("zigvet: {s}\n\n", .{message});
            std.debug.print("{s}", .{usage});
            return 2;
        },
    }
    try out.flush();
    return 0;
}

/// `zigvet skill`: prints what of the guide was asked for, or installs
/// the stub. Returns the exit status.
fn printSkill(arena: std.mem.Allocator, io: Io, out: *Io.Writer, what: Skill) !u8 {
    switch (what) {
        .short => for (skill.short) |piece| try out.writeAll(piece),
        .all => try out.writeAll(skill.text),
        // Checked when parsed. A blank line between two, as in the guide.
        .rules => |names| for (names, 0..) |name, i| {
            if (i > 0) try out.writeByte('\n');
            try out.print("{s}\n", .{std.mem.trimEnd(u8, skill.partOf(name).?, "\n")});
        },
        .install => |dir| {
            const path = skill.install(arena, io, dir) catch |err| {
                std.debug.print("zigvet: {s}: {t}\n", .{ dir, err });
                return 2;
            };
            try out.print("{s}\n", .{path});
        },
    }
    try out.flush();
    return 0;
}

/// What of the skill `zigvet skill` asks for.
const Skill = union(enum) {
    /// The guide without the rules' parts.
    short,
    /// The whole guide.
    all,
    /// These rules' parts, in the order named.
    rules: []const []const u8,
    /// The directory to install the stub under.
    install: []const u8,
};

/// What the command line asks for.
const Command = union(enum) {
    run: struct {
        paths: []const []const u8,
        /// Cleaned, as `walk.collect` cleans the paths it lists.
        excludes: []const []const u8,
        format: report.Format,
        summary: bool,
    },
    help,
    version,
    skill: Skill,
    /// Why the command line cannot be run; empty when the usage alone says.
    usage_error: []const u8,
};

/// `-h` and `--help`, `--version`, and an unknown option take effect where
/// they stand; anything after them is not read.
fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    // A path named skill is given as ./skill.
    if (args.len > 0 and std.mem.eql(u8, args[0], "skill")) return parseSkill(arena, args[1..]);
    var paths: std.ArrayList([]const u8) = .empty;
    var excludes: std.ArrayList([]const u8) = .empty;
    var format: report.Format = .text;
    var summary = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.eql(u8, arg, "--version")) return .version;
        if (std.mem.eql(u8, arg, "--summary")) {
            summary = true;
            continue;
        }
        if (optionValue(args, &i, "--exclude")) |path| {
            if (path.len == 0) return .{ .usage_error = "--exclude needs a path" };
            try excludes.append(arena, try std.Io.Dir.path.resolveAlloc(arena, &.{path}));
        } else if (optionValue(args, &i, "--format")) |name| {
            format = std.meta.stringToEnum(report.Format, name) orelse
                return .{ .usage_error = try arena.print("--format takes text, github or json, not '{s}'", .{name}) };
        } else if (arg.len > 1 and arg[0] == '-') {
            return .{ .usage_error = try arena.print("unknown option '{s}'", .{arg}) };
        } else try paths.append(arena, arg);
    }
    if (paths.items.len == 0) return .{ .usage_error = "" };
    return .{ .run = .{ .paths = paths.items, .excludes = excludes.items, .format = format, .summary = summary } };
}

/// `zigvet skill`, given what follows `skill`.
fn parseSkill(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    const takes = "zigvet skill takes rule names, --all or --install <dir>, or nothing";
    if (args.len == 0) return .{ .skill = .short };
    if (std.mem.eql(u8, args[0], "--all")) return if (args.len == 1) .{ .skill = .all } else .{ .usage_error = takes };
    var i: usize = 0;
    if (optionValue(args, &i, "--install")) |dir| {
        if (dir.len == 0) return .{ .usage_error = "--install needs a directory" };
        return if (i + 1 == args.len) .{ .skill = .{ .install = dir } } else .{ .usage_error = takes };
    }
    for (args) |name| {
        if (std.mem.startsWith(u8, name, "-")) return .{ .usage_error = takes };
    }
    for (args) |name| if (skill.partOf(name) == null)
        return .{ .usage_error = try arena.print("zigvet has no rule named '{s}'; it has {s}", .{ name, try skill.names(arena) }) };
    return .{ .skill = .{ .rules = args } };
}

/// The value of option `name` if `args[i.*]` is it, given as `name value`
/// or `name=value`; "" when the value is missing. Moves `i` past a value
/// given on its own.
fn optionValue(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const arg = args[i.*];
    if (std.mem.eql(u8, arg, name)) {
        i.* += 1;
        return if (i.* < args.len) args[i.*] else "";
    }
    return std.mem.cutPrefix(u8, std.mem.cutPrefix(u8, arg, name) orelse return null, "=");
}

test "a named path that yields no file to check is an error, not a clean run" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "empty");
    for ([_][]const u8{ "only-hidden/.cache/a.zig", "only-hidden/._a.zig", "gen/a.zig", "notes.txt" }) |sub_path| {
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(sub_path) orelse ".");
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    // A file named outright is checked whatever its extension, and a hidden
    // directory named outright is walked.
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ exe, "empty", "only-hidden", "only-hidden/.cache", "notes.txt", "gen", "--exclude", "gen/a.zig" },
        .cwd = .{ .dir = tmp.dir },
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(
        \\zigvet: empty: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)
        \\zigvet: only-hidden: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)
        \\zigvet: gen: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)
        \\
    , result.stderr);
}

test "a pipe is read once and checked, not found empty the second time (#456)" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f(n: u8) []const u8 { return &.{n}; }\n" });
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);
    // A named pipe hung: opened again, it waits for a writer that has gone.
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "cat a.zig | \"$0\" --summary /dev/stdin; echo $?; mkfifo p.zig && { cat a.zig > p.zig & } && \"$0\" --summary p.zig; echo $?", exe },
        .cwd = .{ .dir = tmp.dir },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    const summary = "zigvet: checked 1 file, 1 finding (escape 1)\n";
    try std.testing.expectEqualStrings(summary ++ summary, result.stderr);
    try std.testing.expectEqual(2, std.mem.count(u8, result.stdout, ":1:33: escape: "));
    try std.testing.expectEqual(2, std.mem.count(u8, result.stdout, "\n1\n"));
}

test "--summary says on stderr what was checked and reported, in every format" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f() []const u8 {\n    return &.{g()};\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "fn g() u8 {\n    return 1;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "" });
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    const cases = [_]struct { argv: []const []const u8, exit: u8, stdout: []const u8, stderr: []const u8 }{
        .{ .argv = &.{ exe, "--summary", "--format", "json", "b.zig" }, .exit = 0, .stdout = "[]\n", .stderr = "zigvet: checked 1 file, no findings\n" },
        .{
            .argv = &.{ exe, ".", "--summary", "--format", "github" },
            .exit = 1,
            .stdout = "::error file=a.zig,line=2,col=12,title=zigvet escape::anonymous array made here leaves f through return. hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const\n",
            .stderr = "zigvet: checked 2 files, 1 finding (escape 1)\n",
        },
        // Without it, a clean run says nothing at all.
        .{ .argv = &.{ exe, "b.zig" }, .exit = 0, .stdout = "", .stderr = "" },
    };
    for (cases) |case| {
        const result = try std.process.run(gpa, io, .{ .argv = case.argv, .cwd = .{ .dir = tmp.dir } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case.exit }, result.term);
        try std.testing.expectEqualStrings(case.stdout, result.stdout);
        try std.testing.expectEqualStrings(case.stderr, result.stderr);
    }
}

test "unrun reads every file checked before it reports one, and an allow comment covers it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "storage");
    const files = [_][2][]const u8{
        .{ "root.zig", "pub const storage = @import(\"storage.zig\");\ntest { _ = storage; }\n" },
        .{ "storage.zig", "pub const s3 = @import(\"storage/s3.zig\");\npub const disk = @import(\"storage/disk.zig\");\ntest \"storage\" {}\n" },
        .{ "storage/s3.zig", "test \"s3\" {}\n" },
        .{ "storage/disk.zig", "// zigvet: allow unrun its own build step runs it\ntest \"disk\" {}\n" },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    const result = try std.process.run(gpa, io, .{ .argv = &.{ exe, "." }, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    // The path as zigvet prints it, with Windows's separator there.
    try std.testing.expectEqualStrings("storage" ++ std.Io.Dir.path.sep_str ++
        \\s3.zig:1:1: unrun: nothing the tests reach refers to this file, so its test never runs
        \\    hint: add `_ = s3;` to a test block in storage.zig
        \\
    , result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "noteWalked: a directory's files are recorded, a file named by itself is not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const clean = struct {
        fn clean(a: std.mem.Allocator, path: []const u8) ![]const u8 {
            return std.Io.Dir.path.resolveAlloc(a, &.{path});
        }
    }.clean;
    var walked: Walked = .empty;
    try noteWalked(arena, &walked, "./a.zig", &.{try clean(arena, "a.zig")});
    try noteWalked(arena, &walked, "src/", &.{ try clean(arena, "src/b.zig"), try clean(arena, "src/sub/c.zig") });
    // A directory that holds one file.
    try noteWalked(arena, &walked, "one", &.{try clean(arena, "one/d.zig")});
    try std.testing.expectEqual(3, walked.count());
    try std.testing.expect(!walked.contains(try clean(arena, "a.zig")));
    try std.testing.expect(walked.contains(try clean(arena, "src/sub/c.zig")));
    try std.testing.expect(walked.contains(try clean(arena, "one/d.zig")));
}

test "unrun does not report files named by themselves, whose test root may not be among them (#215)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    const files = [_][2][]const u8{
        .{ "root.zig", "pub const units = @import(\"sub/units.zig\");\npub const server = @import(\"sub/server.zig\");\ntest { @import(\"std\").testing.refAllDecls(@This()); }\n" },
        .{ "sub/server.zig", "const units = @import(\"units.zig\");\npub fn limit() u64 {\n    return units.default_limit;\n}\n" },
        .{ "sub/units.zig", "pub const default_limit: u64 = 512;\ntest \"the default limit\" {}\n" },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    const sep = std.Io.Dir.path.sep_str;
    const cases = [_]struct { argv: []const []const u8, exit: u8, stdout: []const u8 }{
        // The whole project: root.zig reaches both.
        .{ .argv = &.{ exe, "." }, .exit = 0, .stdout = "" },
        // The files a change touched, as `zigvet $(git diff --name-only)` gives them.
        .{ .argv = &.{ exe, "sub/server.zig", "./sub/units.zig" }, .exit = 0, .stdout = "" },
        // A directory is read as all there is: its root is taken to be in it.
        .{
            .argv = &.{ exe, "sub" },
            .exit = 1,
            .stdout = "sub" ++ sep ++ "units.zig:2:1: unrun: nothing the tests reach refers to this file, so its test never runs\n" ++
                "    hint: add `test { _ = units; }` to sub" ++ sep ++ "server.zig\n",
        },
    };
    for (cases) |case| {
        const result = try std.process.run(gpa, io, .{ .argv = case.argv, .cwd = .{ .dir = tmp.dir } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case.exit }, result.term);
        try std.testing.expectEqualStrings(case.stdout, result.stdout);
        try std.testing.expectEqualStrings("", result.stderr);
    }
}

test "twice reads a release where another file checked declares it (#216)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{
            "sock.zig",
            \\pub const Sock = struct {
            \\    fd: i32,
            \\    pub fn close(s: *Sock) void {
            \\        if (s.fd < 0) return;
            \\        s.fd = -1;
            \\    }
            \\    pub fn destroy(s: *Sock) void {
            \\        _ = s;
            \\    }
            \\};
            \\
        },
        .{
            "sock_test.zig",
            \\const Sock = @import("sock.zig").Sock;
            \\test "closed by hand, and again by its defer" {
            \\    var s: Sock = .{ .fd = 3 };
            \\    defer s.close();
            \\    s.close();
            \\}
            \\test "destroyed by hand, and again by its defer" {
            \\    var s: Sock = .{ .fd = 3 };
            \\    defer s.destroy();
            \\    s.destroy();
            \\}
            \\
        },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    const destroyed =
        \\sock_test.zig:10:5: twice: `s.destroy()` here, and the defer above it does the same again when its block ends
        \\    hint: the defer above runs however its block is left; drop this one, or to release here, make the defer conditional (`defer if (open) ...`) and clear what it tests
        \\
    ;
    const cases = [_]struct { argv: []const []const u8, exit: u8, stdout: []const u8 }{
        // `close` stores to what it closes, which sock.zig shows; `destroy` does not.
        .{ .argv = &.{ exe, "." }, .exit = 1, .stdout = destroyed },
        .{ .argv = &.{ exe, "sock_test.zig", "sock.zig" }, .exit = 1, .stdout = destroyed },
        // Without sock.zig neither can be read, and neither is reported.
        .{ .argv = &.{ exe, "sock_test.zig" }, .exit = 0, .stdout = "" },
    };
    for (cases) |case| {
        const result = try std.process.run(gpa, io, .{ .argv = case.argv, .cwd = .{ .dir = tmp.dir } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case.exit }, result.term);
        try std.testing.expectEqualStrings(case.stdout, result.stdout);
        try std.testing.expectEqualStrings("", result.stderr);
    }
}

test "hoard reads a function handed to another file's wrapper around the fuzz call (#136)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "testing");
    const files = [_][2][]const u8{
        .{
            "testing/fuzzing.zig",
            \\const std = @import("std");
            \\pub fn run(context: anytype, comptime testOne: fn (@TypeOf(context), *std.testing.Smith) anyerror!void) anyerror!void {
            \\    try std.testing.fuzz(context, struct {
            \\        fn one(ctx: @TypeOf(context), smith: *std.testing.Smith) anyerror!void {
            \\            try testOne(ctx, smith);
            \\        }
            \\    }.one, .{});
            \\}
            \\
        },
        .{ "lib.zig", "pub const fuzzing = @import(\"testing/fuzzing.zig\");\n" },
        .{
            "render.zig",
            \\const std = @import("std");
            \\const fuzzing = @import("testing/fuzzing.zig");
            \\const lib = @import("lib.zig");
            \\fn leaky(_: void, _: *std.testing.Smith) anyerror!void {
            \\    _ = try std.heap.page_allocator.alloc(u8, 1);
            \\}
            \\fn deep(_: void, _: *std.testing.Smith) anyerror!void {
            \\    _ = try std.heap.c_allocator.create(u64);
            \\}
            \\test "fuzz" {
            \\    try fuzzing.run({}, leaky);
            \\    try lib.fuzzing.run({}, deep);
            \\}
            \\
        },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    const result = try std.process.run(gpa, io, .{ .argv = &.{ exe, "." }, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try std.testing.expectEqualStrings(
        \\render.zig:5:13: hoard: `std.heap.page_allocator.alloc` takes memory from `std.heap.page_allocator` that fuzz target 'leaky' never gives back, so it piles up over every input, and the runner's leak check sees only std.testing.allocator
        \\    hint: take it from std.testing.allocator, which the runner checks after each input, or give it back before the input ends (`defer`)
        \\render.zig:8:13: hoard: `std.heap.c_allocator.create` takes memory from `std.heap.c_allocator` that fuzz target 'deep' never gives back, so it piles up over every input, and the runner's leak check sees only std.testing.allocator
        \\    hint: take it from std.testing.allocator, which the runner checks after each input, or give it back before the input ends (`defer`)
        \\
    , result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "parseArgs: paths and excludes, in any order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run = (try parseArgs(arena, &.{ "src", "--exclude", "./_tmp/", "--exclude=src/vendor", "build.zig" })).run;
    try std.testing.expectEqual(2, run.paths.len);
    try std.testing.expectEqualStrings("src", run.paths[0]);
    try std.testing.expectEqualStrings("build.zig", run.paths[1]);
    try std.testing.expectEqual(2, run.excludes.len);
    try std.testing.expectEqualStrings("_tmp", run.excludes[0]);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.resolveAlloc(arena, &.{"src/vendor"}), run.excludes[1]);
    try std.testing.expectEqual(.text, run.format);
}

test "parseArgs: --format" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(.github, (try parseArgs(arena, &.{ "--format", "github", "src" })).run.format);
    try std.testing.expectEqual(.json, (try parseArgs(arena, &.{ "src", "--format=json" })).run.format);
    try std.testing.expect(!(try parseArgs(arena, &.{"src"})).run.summary);
    try std.testing.expect((try parseArgs(arena, &.{ "src", "--summary" })).run.summary);
    try std.testing.expectEqualStrings("--format takes text, github or json, not 'xml'", (try parseArgs(arena, &.{ "--format", "xml", "src" })).usage_error);
    try std.testing.expectEqualStrings("--format takes text, github or json, not ''", (try parseArgs(arena, &.{ "src", "--format" })).usage_error);
    try std.testing.expectEqualStrings("unknown option '--formats'", (try parseArgs(arena, &.{ "--formats", "src" })).usage_error);
}

test "parseArgs: help, version and usage errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(try parseArgs(arena, &.{ "src", "--help" }) == .help);
    try std.testing.expect(try parseArgs(arena, &.{ "-h", "-x" }) == .help);
    try std.testing.expect(try parseArgs(arena, &.{ "--version", "src" }) == .version);
    try std.testing.expectEqualStrings("--exclude needs a path", (try parseArgs(arena, &.{ "src", "--exclude" })).usage_error);
    try std.testing.expectEqualStrings("--exclude needs a path", (try parseArgs(arena, &.{ "src", "--exclude=" })).usage_error);
    try std.testing.expectEqualStrings("unknown option '-x'", (try parseArgs(arena, &.{ "-x", "--help" })).usage_error);
    try std.testing.expectEqualStrings("", (try parseArgs(arena, &.{})).usage_error);
    try std.testing.expectEqualStrings("", (try parseArgs(arena, &.{ "--exclude", "src" })).usage_error);
}

test "parseArgs: zigvet skill" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const takes = "zigvet skill takes rule names, --all or --install <dir>, or nothing";
    try std.testing.expect((try parseArgs(arena, &.{"skill"})).skill == .short);
    try std.testing.expect((try parseArgs(arena, &.{ "skill", "--all" })).skill == .all);
    const two = (try parseArgs(arena, &.{ "skill", "twice", "escape" })).skill.rules;
    try std.testing.expectEqual(2, two.len);
    try std.testing.expectEqualStrings("twice", two[0]);
    try std.testing.expectEqualStrings("escape", two[1]);
    try std.testing.expectEqualStrings("d", (try parseArgs(arena, &.{ "skill", "--install", "d" })).skill.install);
    try std.testing.expectEqualStrings("d", (try parseArgs(arena, &.{ "skill", "--install=d" })).skill.install);
    const no_rule = (try parseArgs(arena, &.{ "skill", "escape", "src" })).usage_error;
    try std.testing.expect(std.mem.startsWith(u8, no_rule, "zigvet has no rule named 'src'; it has escape, freed, "));
    try std.testing.expect(std.mem.endsWith(u8, no_rule, ", untested"));
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "--all", "escape" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "escape", "--all" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "--install", "d", "src" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "-h" })).usage_error);
    try std.testing.expectEqualStrings("--install needs a directory", (try parseArgs(arena, &.{ "skill", "--install" })).usage_error);
    // A directory named skill is ./skill, or comes after another path.
    try std.testing.expectEqualStrings("./skill", (try parseArgs(arena, &.{"./skill"})).run.paths[0]);
    try std.testing.expectEqualStrings("skill", (try parseArgs(arena, &.{ "src", "skill" })).run.paths[1]);
}

test "zigvet skill prints the short guide, a rule's part, or the whole; --install writes the stub" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    const short = try std.mem.concat(gpa, u8, &skill.short);
    defer gpa.free(short);
    const escape = skill.partOf("escape").?;
    const twice = skill.partOf("twice").?;
    // Each part ends with a blank line, which separates two.
    const two = try std.mem.concat(gpa, u8, &.{ escape, twice[0 .. twice.len - 1] });
    defer gpa.free(two);
    const cases = [_]struct { argv: []const []const u8, stdout: []const u8 }{
        .{ .argv = &.{"skill"}, .stdout = short },
        .{ .argv = &.{ "skill", "--all" }, .stdout = skill.text },
        .{ .argv = &.{ "skill", "escape" }, .stdout = escape[0 .. escape.len - 1] },
        .{ .argv = &.{ "skill", "escape", "twice" }, .stdout = two },
    };
    for (cases) |case| {
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, case.argv });
        defer gpa.free(argv);
        const printed = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        defer gpa.free(printed.stdout);
        defer gpa.free(printed.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, printed.term);
        try std.testing.expectEqualStrings(case.stdout, printed.stdout);
        try std.testing.expectEqualStrings("", printed.stderr);
    }

    const unknown = try std.process.run(gpa, io, .{ .argv = &.{ exe, "skill", "allow" }, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(unknown.stdout);
    defer gpa.free(unknown.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, unknown.term);
    try std.testing.expectEqualStrings("", unknown.stdout);
    try std.testing.expect(std.mem.startsWith(u8, unknown.stderr, "zigvet: zigvet has no rule named 'allow'; it has escape, "));

    const installed = try std.process.run(gpa, io, .{ .argv = &.{ exe, "skill", "--install", "agents" }, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(installed.stdout);
    defer gpa.free(installed.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, installed.term);
    try std.testing.expectEqualStrings("agents" ++ std.Io.Dir.path.sep_str ++ "zigvet" ++ std.Io.Dir.path.sep_str ++ "SKILL.md\n", installed.stdout);
    const written = try tmp.dir.readFileAlloc(io, "agents/zigvet/SKILL.md", gpa, .limited(1 << 20));
    defer gpa.free(written);
    try std.testing.expectEqualStrings(skill.stub, written);
}

test "the skill names every flag zigvet takes, and no other" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const in_usage = try flags(arena, usage);
    var in_skill = try flags(arena, skill.text);
    // Another command's, in `zig fetch --save`.
    try std.testing.expect(in_skill.swapRemove("--save"));
    var ok = true;
    for (in_usage.keys()) |flag| if (!in_skill.contains(flag)) {
        std.debug.print("{s} is in --help but not in the skill\n", .{flag});
        ok = false;
    };
    for (in_skill.keys()) |flag| if (!in_usage.contains(flag)) {
        std.debug.print("{s} is in the skill but zigvet does not take it\n", .{flag});
        ok = false;
    };
    try std.testing.expect(ok);
    try std.testing.expectEqual(7, in_usage.count());
}

/// Every `--flag` in `text`.
fn flags(arena: std.mem.Allocator, text: []const u8) !std.array_hash_map.String(void) {
    var out: std.array_hash_map.String(void) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, text, i, "--")) |at| {
        i = at + 2;
        if (at > 0 and (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '-')) continue;
        var end = i;
        while (end < text.len and (std.ascii.isLower(text[end]) or (text[end] == '-' and end + 1 < text.len and std.ascii.isLower(text[end + 1])))) end += 1;
        if (end == i) continue;
        try out.put(arena, text[at..end], {});
        i = end;
    }
    return out;
}

test "findings land where stdout's file is, not over its start" {
    // On Windows, `std.process.spawn` opens the file again for the child
    // rather than passing on the handle, so the child's position starts at
    // 0 whatever the writer does, and the shared file cannot be set up.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f(x: u32) []const u32 {\n    return &.{x + 1};\n}\n" });

    // As `{ echo before; zigvet a.zig; echo after; } > out.txt` leaves it:
    // stdout is a regular file, already written to, that the shell writes
    // again after zigvet exits.
    const out = try tmp.dir.createFile(io, "out.txt", .{});
    defer out.close(io);
    try out.writeStreamingAll(io, "before\n");
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, "a.zig" },
        .cwd = .{ .dir = tmp.dir },
        .stdout = .{ .file = out },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try child.wait(io));
    try out.writeStreamingAll(io, "after\n");

    const got = try tmp.dir.readFileAlloc(io, "out.txt", gpa, .limited(4096));
    defer gpa.free(got);
    try std.testing.expectEqualStrings(
        \\before
        \\a.zig:2:12: escape: anonymous array made here leaves f through return
        \\    hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const
        \\after
        \\
    , got);
}

test {
    _ = @import("alias.zig");
    _ = @import("allow.zig");
    _ = @import("cached.zig");
    _ = @import("cancel.zig");
    _ = @import("cases.zig");
    _ = @import("children.zig");
    _ = @import("clobber.zig");
    _ = @import("copy.zig");
    _ = @import("depth.zig");
    _ = @import("escape.zig");
    _ = @import("expect.zig");
    _ = @import("fit.zig");
    _ = @import("flush.zig");
    _ = @import("freed.zig");
    _ = @import("grow.zig");
    _ = @import("guards.zig");
    _ = @import("hints.zig");
    _ = @import("hoard.zig");
    _ = @import("ints.zig");
    _ = @import("positional.zig");
    _ = @import("race.zig");
    _ = @import("kept.zig");
    _ = @import("narrow.zig");
    _ = @import("counter.zig");
    _ = @import("opath.zig");
    _ = @import("tail.zig");
    _ = @import("buckets.zig");
    _ = @import("handed.zig");
    _ = @import("hollow.zig");
    _ = @import("remainder.zig");
    _ = @import("parsed.zig");
    _ = @import("orphan.zig");
    _ = @import("nameless.zig");
    _ = @import("gone.zig");
    _ = @import("capped.zig");
    _ = @import("lenient.zig");
    _ = @import("unclosed.zig");
    _ = @import("stale.zig");
    _ = @import("unset.zig");
    _ = @import("skipped.zig");
    _ = @import("moot.zig");
    _ = @import("unseen.zig");
    _ = @import("shallow.zig");
    _ = @import("mixed.zig");
    _ = @import("untested.zig");
    _ = @import("leak.zig");
    _ = @import("owner.zig");
    _ = @import("refill.zig");
    _ = @import("report.zig");
    _ = @import("skill.zig");
    _ = @import("sweep.zig");
    _ = @import("torn.zig");
    _ = @import("twice.zig");
    _ = @import("types.zig");
    _ = @import("unlock.zig");
    _ = @import("unrun.zig");
    _ = @import("vet.zig");
    _ = @import("walk.zig");
    _ = @import("wipe.zig");
    _ = @import("wrap.zig");
}
