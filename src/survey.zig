//! One pass over the files of a run, once they are read: what the rules
//! that read across files learn of each, then each file checked with it.
//! `main` runs it, and so do the case corpus and the fuzzer, so that what
//! they try is what a run does (#504).

const std = @import("std");
const Io = std.Io;

const depth = @import("depth.zig");
const errors = @import("errors.zig");
const hoard = @import("hoard.zig");
const narrow = @import("narrow.zig");
const orphan = @import("orphan.zig");
const report = @import("report.zig");
const twice = @import("twice.zig");
const unrun = @import("unrun.zig");
const unset = @import("unset.zig");
const vet = @import("vet.zig");

/// `Ast` offsets are 32-bit.
const max_source_bytes = std.math.maxInt(u32);

/// What `vetAll` did.
pub const Vetted = struct {
    /// How many files were checked, and how many reports they gave.
    checked: usize = 0,
    reported: usize = 0,
    /// Whether a file could not be read, or not parsed, which is said on
    /// stderr.
    unread: bool = false,
};

/// Checks `sources`, the text of each of `paths`, and writes what is found
/// to `reports`. `walked` holds the paths found under a directory given;
/// the others were named by themselves.
pub fn vetAll(gpa: std.mem.Allocator, arena: std.mem.Allocator, paths: []const []const u8, sources: []const Source, walked: *const Walked, reports: *report.Out) !Vetted {
    var survey: Survey = try .read(gpa, arena, paths, sources, walked);
    const unrun_found = try survey.resolver.check();
    var done: Vetted = .{};
    for (paths, sources, unrun_found, 0..) |path, source, found, f| {
        const text = switch (source) {
            .text => |text| text,
            .failed => |err| {
                std.debug.print("zigvet: {s}: {t}\n", .{ path, err });
                done.unread = true;
                continue;
            },
        };
        if (try vetFile(gpa, path, text, survey.across(f, found), reports)) |count| {
            done.reported += count;
            done.checked += 1;
        } else done.unread = true;
    }
    return done;
}

/// What the rules that read across files learn of every file checked,
/// read before any file is reported: unrun asks which files the tests
/// reach, and hoard which wrappers around the fuzz call the files declare.
/// A file it cannot parse here is taken to be reached, with every file its
/// text names, and one it cannot read may import anything.
pub const Survey = struct {
    summaries: []unrun.Summary,
    fuzz_wrappers: [][]const hoard.Wrapper,
    /// For hoard: the functions each file declares that keep memory they
    /// take from an allocator they are handed. Read only when a file of
    /// the run fuzzes.
    keepers: ?[][]const hoard.Keeper,
    /// For twice: the functions each file declares that a release written
    /// in another may lead to.
    functions: [][]const twice.Fn,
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
    /// For cancel: the files, each parsed again when a call leads to what
    /// it declares.
    files: errors.Files,
    /// Whether any file declares a wrapper: most runs have none, and
    /// hoard then has no call to look for.
    wraps: bool,
    /// Which file a name leads to.
    resolver: unrun.Resolver,

    /// `sources` holds the text of each of `paths`, and `walked` the paths
    /// found under a directory given; the others were named by themselves.
    pub fn read(gpa: std.mem.Allocator, arena: std.mem.Allocator, paths: []const []const u8, sources: []const Source, walked: *const Walked) !Survey {
        const summaries = try arena.alloc(unrun.Summary, paths.len);
        const fuzz_wrappers = try arena.alloc([]const hoard.Wrapper, paths.len);
        const fuzzed = for (sources) |source| {
            if (source == .text and hoard.fuzzes(source.text)) break true;
        } else false;
        const keepers = try arena.alloc([]const hoard.Keeper, paths.len);
        @memset(keepers, &.{});
        const functions = try arena.alloc([]const twice.Fn, paths.len);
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
            if (tree.errors.len == 0) declared.* = try twice.functions(gpa, arena, &tree);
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
            .files = try .init(arena, try Source.texts(arena, sources)),
            .wraps = any,
            .resolver = try .init(arena, summaries),
        };
    }

    /// What file `f` is checked with, `found` being unrun's finding in it.
    pub fn across(s: *Survey, f: usize, found: []const report.Finding) vet.Across {
        return .{
            .extra = found,
            .wrapped = if (s.wraps) .{ .wrappers = s.fuzz_wrappers, .resolver = &s.resolver, .file = f } else null,
            .keepers = if (s.keepers) |keepers| .{ .keepers = keepers, .resolver = &s.resolver, .file = f } else null,
            .elsewhere = .{ .functions = s.functions, .resolver = &s.resolver, .file = f },
            .takers = .{ .takers = s.takers, .resolver = &s.resolver, .file = f },
            .parameters = .{ .params = s.parameters, .fields = s.fields, .resolver = &s.resolver, .file = f },
            .fillers = .{ .fillers = s.fillers, .resolver = &s.resolver, .file = f },
            .declared = .{ .files = &s.files, .resolver = &s.resolver, .file = f },
        };
    }
};

/// What reading a file gave. Each is read once, before any is checked: a
/// pipe has nothing left to give a second time (#456), and a file saved
/// while zigvet runs would be another text than the one surveyed.
pub const Source = union(enum) {
    text: [:0]const u8,
    /// Why it could not be read. The run says so when it comes to the file.
    failed: anyerror,

    /// Reads `paths`, relative to `cwd`. The texts are owned by `gpa`.
    pub fn readAll(gpa: std.mem.Allocator, io: Io, cwd: Io.Dir, paths: []const []const u8) std.mem.Allocator.Error![]Source {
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

    /// The text of each of `sources`, null for one that could not be read.
    fn texts(arena: std.mem.Allocator, sources: []const Source) std.mem.Allocator.Error![]const ?[:0]const u8 {
        const all = try arena.alloc(?[:0]const u8, sources.len);
        for (all, sources) |*each, source| each.* = switch (source) {
            .text => |text| text,
            .failed => null,
        };
        return all;
    }

    /// Frees the first `read` of `sources`, and the list.
    pub fn freeAll(gpa: std.mem.Allocator, sources: []Source, read: usize) void {
        for (sources[0..read]) |source| switch (source) {
            .text => |text| gpa.free(text),
            .failed => {},
        };
        gpa.free(sources);
    }
};

/// The files found under a directory given on the command line.
pub const Walked = std.StringHashMapUnmanaged(void);

/// Records in `walked` what path argument `arg` listed, `added`, when it
/// is a directory. A file lists itself alone, cleaned as `walk.collect`
/// cleans it, and is left out: what refers to it may not have been given.
pub fn noteWalked(arena: std.mem.Allocator, walked: *Walked, arg: []const u8, added: []const []const u8) std.mem.Allocator.Error!void {
    if (added.len == 1 and std.mem.eql(u8, added[0], try std.Io.Dir.path.resolveAlloc(arena, &.{arg}))) return;
    for (added) |path| try walked.put(arena, path, {});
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
