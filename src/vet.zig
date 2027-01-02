//! Checks one file: parse it, run every rule, print what is left after the
//! allow comments. One rule, unrun, reads every file checked; main finds
//! its reports first and hands each file its own.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const alias = @import("alias.zig");
const allow = @import("allow.zig");
const cached = @import("cached.zig");
const cancel = @import("cancel.zig");
const copy = @import("copy.zig");
const errors = @import("errors.zig");
const escape = @import("escape.zig");
const fit = @import("fit.zig");
const flush = @import("flush.zig");
const freed = @import("freed.zig");
const grow = @import("grow.zig");
const leak = @import("leak.zig");
const hoard = @import("hoard.zig");
const positional = @import("positional.zig");
const race = @import("race.zig");
// Named for the rule, apart from the findings this file keeps.
const kept_rule = @import("kept.zig");
const owner = @import("owner.zig");
const torn = @import("torn.zig");
const twice = @import("twice.zig");
const sweep = @import("sweep.zig");
const unlock = @import("unlock.zig");
const wipe = @import("wipe.zig");
const refill = @import("refill.zig");
const narrow = @import("narrow.zig");
const counter = @import("counter.zig");
const opath = @import("opath.zig");
const tail = @import("tail.zig");
const buckets = @import("buckets.zig");
const handed = @import("handed.zig");
const hollow = @import("hollow.zig");
const remainder = @import("remainder.zig");
const parsed = @import("parsed.zig");
const orphan = @import("orphan.zig");
const nameless = @import("nameless.zig");
const gone = @import("gone.zig");
const capped = @import("capped.zig");
const lenient = @import("lenient.zig");
const unclosed = @import("unclosed.zig");
const stale = @import("stale.zig");
const unset = @import("unset.zig");
const skipped = @import("skipped.zig");
const moot = @import("moot.zig");
const unseen = @import("unseen.zig");
const shallow = @import("shallow.zig");
const mixed = @import("mixed.zig");
const untested = @import("untested.zig");
const unequal = @import("unequal.zig");
const digits = @import("digits.zig");
const backward = @import("backward.zig");
const lost = @import("lost.zig");
const seeded = @import("seeded.zig");
const overrun = @import("overrun.zig");
const shifted = @import("shifted.zig");
const wrap = @import("wrap.zig");
const Types = @import("types.zig").Types;
const report = @import("report.zig");
const Finding = report.Finding;

pub const Error = Allocator.Error || Writer.Error;

/// What a file's rules learn from the other files checked in the same
/// run.
pub const Across = struct {
    /// What the rules that read every file found in this one: unrun's.
    extra: []const Finding = &.{},
    /// For hoard: the wrappers around a fuzz call the files declare, and
    /// how this file's names reach them.
    wrapped: ?hoard.Wrapped = null,
    /// For hoard: the functions the files declare that keep memory they
    /// take from an allocator they are handed.
    keepers: ?hoard.Elsewhere = null,
    /// For twice: what the files declare that a release in this one may
    /// lead to, and how this file's names reach them.
    elsewhere: ?twice.Elsewhere = null,
    /// For orphan: what the files' functions take whatever happens, that a
    /// call in this one may hand them, and how this file's names reach
    /// them.
    takers: ?orphan.Elsewhere = null,
    /// For narrow: the parameters the files' functions declare that a
    /// call in this one may widen a sum to, the fields their structs
    /// declare that an initializer may, and how this file's names reach
    /// them.
    parameters: ?narrow.Elsewhere = null,
    /// For unset: the functions the files declare that fill what a
    /// parameter points at in a loop an error can leave, and how this
    /// file's names reach them.
    fillers: ?unset.Elsewhere = null,
    /// For cancel: the functions and the error sets the files declare, and
    /// how this file's names reach them.
    declared: ?errors.Elsewhere = null,
};

/// `vetTree` of text that is our own, in a test or the guide. A file is
/// read with `depth.parse`, which does not parse one nested too deep.
pub fn vetSource(gpa: Allocator, path: []const u8, source: [:0]const u8, across: Across, out: *report.Out) Error!usize {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    return vetTree(gpa, path, &tree, across, out);
}

/// Writes `tree`'s parse errors or, if it parsed, its findings to `out`,
/// naming the file `path`, with what `across` holds for it. Returns how
/// many it wrote.
pub fn vetTree(gpa: Allocator, path: []const u8, tree: *const Ast, across: Across, out: *report.Out) Error!usize {
    if (tree.errors.len > 0) {
        try out.parseErrors(path, tree);
        return tree.errors.len;
    }

    // The rules' working memory and their findings live until the file is
    // written out.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    const kept = try findings(arena_state.allocator(), tree, across);
    // In source order, so each is counted on from the one before.
    var where: report.Locator = .{ .source = tree.source };
    for (kept) |finding| try out.finding(path, where.at(finding.offset), finding);
    return kept.len;
}

/// `vetSource` in the text format, for tests.
fn vetText(path: []const u8, source: [:0]const u8, w: *Writer) Error!usize {
    var out: report.Out = .init(std.testing.allocator, w, .text);
    defer out.deinit();
    return vetSource(std.testing.allocator, path, source, .{}, &out);
}

/// Runs every rule over `tree` and returns the findings no allow comment
/// covers, of those and `across.extra`, and a report for each allow
/// comment that covers none, in source order. Allocated with `arena`.
pub fn findings(arena: Allocator, tree: *const Ast, across: Across) Allocator.Error![]Finding {
    var all: std.ArrayList(Finding) = .empty;
    try all.appendSlice(arena, across.extra);
    // Made once: most rules need it, and each that made its own read the
    // whole tree again (#502).
    const t: Types = try .init(arena, tree);
    try escape.check(arena, t, &all);
    try alias.check(arena, t, &all);
    try cancel.check(arena, t, &all, across.declared);
    try fit.check(arena, t, &all);
    try refill.check(arena, t, &all);
    try owner.check(arena, t, &all);
    try kept_rule.check(arena, t, &all);
    try torn.check(arena, t, &all);
    try twice.check(arena, t, &all, across.elsewhere);
    try sweep.check(arena, t, &all);
    try unlock.check(arena, t, &all);
    try wipe.check(arena, t, &all);
    try freed.check(arena, t, &all);
    try grow.check(arena, t, &all);
    try copy.check(arena, t, &all);
    try flush.check(arena, t, &all);
    try cached.check(arena, t, &all);
    try leak.check(arena, t, &all);
    try hoard.check(arena, t, &all, across.wrapped, across.keepers);
    try positional.check(arena, t, &all);
    try race.check(arena, t, &all);
    try wrap.check(arena, t, &all);
    try narrow.check(arena, t, &all, across.parameters);
    try counter.check(arena, t, &all);
    try opath.check(arena, t, &all);
    try tail.check(arena, t, &all);
    try buckets.check(arena, t, &all);
    try handed.check(arena, t, &all);
    try hollow.check(arena, t, &all);
    try remainder.check(arena, t, &all);
    try parsed.check(arena, t, &all);
    try orphan.check(arena, t, &all, across.takers);
    try nameless.check(arena, t, &all);
    try gone.check(arena, t, &all);
    try capped.check(arena, t, &all);
    try lenient.check(arena, t, &all);
    try unclosed.check(arena, t, &all);
    try stale.check(arena, t, &all);
    try unset.check(arena, t, &all, across.fillers);
    try skipped.check(arena, t, &all);
    try moot.check(arena, t, &all);
    try unseen.check(arena, t, &all);
    try shallow.check(arena, t, &all);
    try mixed.check(arena, t, &all);
    try untested.check(arena, t, &all);
    try unequal.check(arena, t, &all);
    try digits.check(arena, t, &all);
    try backward.check(arena, t, &all);
    try lost.check(arena, t, &all);
    try seeded.check(arena, t, &all);
    try overrun.check(arena, t, &all);
    try shifted.check(arena, t, &all);
    return keep(arena, tree.source, all.items);
}

/// Drops the findings an allow comment covers, adds a report for each allow
/// comment that covers none, and sorts the lot into source order.
fn keep(arena: Allocator, source: []const u8, all: []Finding) Allocator.Error![]Finding {
    const comments = try allow.scan(arena, source);
    const used = try arena.alloc(bool, comments.len);
    @memset(used, false);
    std.mem.sort(Finding, all, {}, Finding.before);
    var covered: Covered = .{ .where = .{ .source = source } };
    var kept: std.ArrayList(Finding) = .empty;
    for (all) |finding| {
        if (if (comments.len > 0) covered.by(finding) else null) |start| {
            if (std.sort.binarySearch(allow.Comment, comments, start, allow.Comment.order)) |i| used[i] = true;
        } else try kept.append(arena, finding);
    }
    for (comments, used) |comment, u| {
        if (!u) try kept.append(arena, allow.unused(comment));
    }
    std.mem.sort(Finding, kept.items, {}, Finding.before);
    return kept.items;
}

/// The allow comments that cover the findings of a file, asked in source
/// order: each line is found from the one before, and what is above it is
/// read once for a rule, however many findings the line has (#465).
const Covered = struct {
    where: report.Locator,
    /// Where the line last asked about starts, and what covers it, for the
    /// rules asked for.
    line: usize = 0,
    rules: std.EnumMap(report.Rule, ?usize) = .empty,

    /// Where the comment that covers `finding` starts, if one does.
    fn by(c: *Covered, finding: Finding) ?usize {
        const rule = finding.rule() orelse return null;
        const line = c.where.at(finding.offset).line_start;
        if (line != c.line) c.rules = .empty;
        c.line = line;
        if (!c.rules.contains(rule)) c.rules.put(rule, allow.covering(c.where.source, line, rule));
        return c.rules.getAssertContains(rule);
    }
};

test "a file that fails to parse reports the parse error with its path" {
    // Same location and message as `zig ast-check` on this source.
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const count = try vetText("src/bad.zig", "const a = 1;\nfn f( {}\n", &out.writer);
    try std.testing.expectEqual(1, count);
    try std.testing.expectEqualStrings(
        "src/bad.zig:2:7: error: expected type expression, found '{'\n",
        out.written(),
    );
}

test "a file that parses and breaks no rule reports nothing" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const count = try vetText("src/ok.zig", "fn f() void {}\n", &out.writer);
    try std.testing.expectEqual(0, count);
    try std.testing.expectEqualStrings("", out.written());
}

test "the rules run on a file and an allow comment drops one report" {
    const gpa = std.testing.allocator;
    const source =
        \\fn f(n: u8) []const u8 {
        \\    if (n == 0) {
        \\        // zigvet: allow escape only called at comptime
        \\        return &.{n};
        \\    }
        \\    return &.{n};
        \\}
        \\
    ;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectEqual(1, try vetText("a.zig", source, &out.writer));
    try std.testing.expectEqualStrings(
        \\a.zig:6:12: escape: anonymous array made here leaves f through return
        \\    hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const
        \\
    , out.written());
}

test "an allow comment that suppresses nothing is reported, with why" {
    const gpa = std.testing.allocator;
    const source =
        \\fn stale(x: u32) u32 {
        \\    // zigvet: allow escape returned by value since the refactor
        \\    return x + 1;
        \\}
        \\fn typo(x: u32) []const u32 {
        \\    // zigvet: allow escpae only run at comptime
        \\    return &.{x + 1};
        \\}
        \\fn noReason(x: u32) []const u32 {
        \\    // zigvet: allow escape
        \\    return &.{x + 1};
        \\}
        \\fn trailing(x: u32) []const u32 {
        \\    return &.{x + 1}; // zigvet: allow escape only run at comptime
        \\}
        \\fn used(x: u32) []const u32 {
        \\    // zigvet: allow escape only run at comptime
        \\    return &.{x + 1};
        \\}
        \\
    ;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectEqual(7, try vetText("a.zig", source, &out.writer));
    try std.testing.expectEqualStrings(
        \\a.zig:2:5: allow: suppresses nothing: no escape finding on the line below it
        \\    hint: delete it, or move it directly above the line it excuses
        \\a.zig:6:5: allow: no rule named 'escpae' (rules: escape, alias, cancel, fit, refill, owner, kept, torn, twice, sweep, unlock, wipe, freed, grow, copy, flush, cached, unrun, leak, hoard, positional, race, wrap, narrow, counter, opath, tail, buckets, handed, hollow, remainder, parsed, orphan, nameless, gone, capped, lenient, unclosed, stale, unset, skipped, moot, unseen, shallow, mixed, untested, unequal, digits, backward, lost, seeded, overrun, shifted)
        \\    hint: write it as `// zigvet: allow <rule> <reason>`
        \\a.zig:7:12: escape: anonymous array made here leaves typo through return
        \\    hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const
        \\a.zig:10:5: allow: gives no reason, so it suppresses nothing
        \\    hint: after the rule's name, say why the report is wrong
        \\a.zig:11:12: escape: anonymous array made here leaves noReason through return
        \\    hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const
        \\a.zig:14:12: escape: anonymous array made here leaves trailing through return
        \\    hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const
        \\a.zig:14:23: allow: applies to the line below it, not its own line
        \\    hint: move it onto its own line, directly above the line it excuses
        \\
    , out.written());
}

test "keep puts findings in source order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const source = "fn f(n: u8) void { _ = &.{n}; _ = &.{n}; }\n";
    const first = std.mem.findScalar(u8, source, '&').?;
    const second = std.mem.findScalarPos(u8, source, first + 1, '&').?;
    const detail: Finding.Detail = .{ .escape = .{ .what = "anonymous array", .function = "f", .sink = .@"return" } };
    var all = [_]Finding{
        .{ .offset = second, .hint = "", .detail = detail },
        .{ .offset = first, .hint = "", .detail = detail },
    };
    const kept = try keep(arena_state.allocator(), source, &all);
    try std.testing.expectEqual(2, kept.len);
    try std.testing.expectEqual(first, kept[0].offset);
    try std.testing.expectEqual(second, kept[1].offset);
}
