//! Rule thirty-nine, stale: an `ArenaAllocator` or `FixedBufferAllocator`
//! copied by value, then allocated from through the original.
//!
//!     var arena: std.heap.ArenaAllocator = .init(gpa);
//!     errdefer arena.deinit();
//!     const a = arena.allocator();
//!     return .{ .arena = arena, .keys = try keysOf(a) };
//!
//! The literal copies `arena` into `.arena` before `keysOf` runs, and `a`
//! points at the local, not at the copy. What the original does after the
//! copy, the copy never learns: an arena's buffer added then is on the
//! original's list alone, so freeing the copy leaks it, and a fixed buffer
//! allocator's copy keeps the `end_index` it had, so its next allocation
//! hands out the bytes the original just did. It compiles clean in every
//! build mode; the debugging allocator says "leaked" only in a test that
//! frees the copy, and the overlap shows only as data written over (#338).
//!
//! What is copied is a local whose type is written
//! `ArenaAllocator` or `FixedBufferAllocator` (`std.heap.` or not), in its
//! annotation or as the receiver of the `init` that makes it. A copy is the
//! local read whole as a value that is kept: the value of a field of a
//! struct literal (`.arena = arena`), of an assignment
//! (`records.arena = arena;`), or of a local's initializer
//! (`var copy = arena;`). What uses the original is an allocator taken from
//! it, `const a = arena.allocator();`, or a call of `arena.allocator()`.
//! It is reported at the copy when one of those comes after it: in a later
//! field of the same literal, or, for a copy that is a statement of its own
//! block (or a literal there), in a later statement of that block.
//!
//! Not reported: the copy as the last use of the original, the usual hand
//! off, after which allocation goes through the copy; a use in a `defer`
//! or `errdefer`, or past a statement that gives the local a new value
//! whole; an allocator name set again from the copy (`a =
//! r.arena.allocator();`); a fixed buffer allocator's copy put back (`const
//! saved = fba; ...; fba = saved;`), which rewinds it (#472); a copy in a branch, with a use after the branch (the branch may
//! leave); the local passed by value to a call or returned on its own; and
//! `arena.state` read out, which is how std means an arena's state to be
//! kept and promoted again.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const Within = types.Within;

/// Appends a finding for every allocator copied by value and then
/// allocated from through the original. Everything is allocated with
/// `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        for (statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            const kind = kindOf(tree, decl) orelse continue;
            var local: Local = .{ .name = tree.tokenSlice(decl.ast.mut_token + 1), .kind = kind };
            try local.check(arena, t, statements[at + 1 ..], findings);
        }
    }
}

/// What keeps its state in its own struct, where a copy cannot follow.
const Kind = enum { arena, fixed_buffer };

/// The kind of allocator the local `decl` declares, by the name its type
/// is written with: in its annotation, or as the receiver of the call
/// that makes it (`std.heap.ArenaAllocator.init(gpa)`).
fn kindOf(tree: *const Ast, decl: Ast.full.VarDecl) ?Kind {
    const type_node = decl.ast.type_node.unwrap() orelse type_node: {
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, decl.ast.init_node.unwrap() orelse return null) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
        break :type_node tree.nodeData(call.ast.fn_expr).node_and_token[0];
    };
    const name = syntax.lastName(tree, type_node) orelse return null;
    if (std.mem.eql(u8, name, "ArenaAllocator")) return .arena;
    if (std.mem.eql(u8, name, "FixedBufferAllocator")) return .fixed_buffer;
    return null;
}

/// One allocator local, followed through the statements after it.
const Local = struct {
    name: []const u8,
    kind: Kind,
    /// The locals holding an allocator taken from it so far
    /// (`const a = arena.allocator();`).
    takers: std.ArrayList([]const u8) = .empty,

    /// Reports each copy of the local in `later`, the statements of its
    /// block after its declaration, that the original is used after.
    fn check(l: *Local, arena: Allocator, t: Types, later: []const Node.Index, findings: *std.ArrayList(Finding)) Allocator.Error!void {
        const tree = t.tree;
        var naming = t.mentioning(later, l.name);
        while (naming.next()) |k| {
            const statement = later[k];
            var nodes = t.within(statement, .no_defers);
            while (nodes.next()) |node| {
                const copy = l.copyAt(tree, node) orelse continue;
                if (l.kind == .fixed_buffer and l.putBack(t, copy, later[k + 1 ..])) continue;
                const use = try l.useAfter(arena, t, copy, statement, later[k + 1 ..]) orelse continue;
                try findings.append(arena, .{
                    .offset = tree.tokenStart(tree.nodeMainToken(copy.value)),
                    .hint = try arena.print("make the copy the last use of '{s}', after everything allocated through it, or allocate through the copy's own `allocator()`", .{l.name}),
                    .detail = .{ .stale = .{
                        .local = l.name,
                        .use = tree.getNodeSource(use.call),
                        .through = use.through,
                        .arena = l.kind == .arena,
                    } },
                });
            }
            try l.take(arena, tree, statement);
        }
    }

    /// Notes the allocator `statement` takes from the local, when it
    /// declares one: `const a = arena.allocator();`.
    fn take(l: *Local, arena: Allocator, tree: *const Ast, statement: Node.Index) Allocator.Error!void {
        const decl = tree.fullVarDecl(statement) orelse return;
        if (!l.isTaking(tree, decl.ast.init_node.unwrap() orelse return)) return;
        try l.takers.append(arena, tree.tokenSlice(decl.ast.mut_token + 1));
    }

    /// Whether `node` is `name.allocator()`.
    fn isTaking(l: *const Local, tree: *const Ast, node: Node.Index) bool {
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return false;
        if (call.ast.params.len != 0 or tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
        const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        return std.mem.eql(u8, tree.tokenSlice(method), "allocator") and syntax.isName(tree, receiver, l.name);
    }

    /// A copy: the local read whole where its value is kept, and the
    /// literal it is a field of, if it is one.
    const Copy = struct { value: Node.Index, literal: ?Node.Index };

    /// The copy `node` makes of the local, when it makes one: the value of
    /// a field of a struct literal, of an assignment to anything but `_`,
    /// or of a local's initializer.
    fn copyAt(l: *const Local, tree: *const Ast, node: Node.Index) ?Copy {
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, node)) |literal| {
            for (literal.ast.fields) |field| if (syntax.isName(tree, field, l.name)) return .{ .value = field, .literal = node };
            return null;
        }
        if (tree.nodeTag(node) == .assign) {
            const target, const value = tree.nodeData(node).node_and_node;
            if (syntax.isName(tree, target, "_") or syntax.isName(tree, target, l.name)) return null;
            return if (syntax.isName(tree, value, l.name)) .{ .value = value, .literal = null } else null;
        }
        const decl = tree.fullVarDecl(node) orelse return null;
        const value = decl.ast.init_node.unwrap() orelse return null;
        return if (syntax.isName(tree, value, l.name)) .{ .value = value, .literal = null } else null;
    }

    /// Whether the copy is given back to the local further on
    /// (`const saved = fba; ...; fba = saved;`): a mark to rewind to, which
    /// drops what the original handed out since (#472). An arena put back
    /// so leaks what it has got since.
    fn putBack(l: *const Local, t: Types, copy: Copy, rest: []const Node.Index) bool {
        const tree = t.tree;
        if (copy.literal != null) return false;
        const parent = t.parents[@backingInt(copy.value)].unwrap() orelse return false;
        const mark = if (tree.fullVarDecl(parent)) |decl| tree.tokenSlice(decl.ast.mut_token + 1) else tree.getNodeSource(tree.nodeData(parent).node_and_node[0]);
        var nodes = t.naming(rest, l.name, .and_defers);
        while (nodes.next()) |node| {
            if (tree.nodeTag(node) != .assign) continue;
            const place, const value = tree.nodeData(node).node_and_node;
            if (syntax.isName(tree, place, l.name) and std.mem.eql(u8, tree.getNodeSource(value), mark)) return true;
        }
        return false;
    }

    /// The first use of the original after `copy`, made in `statement`: in
    /// a later field of the literal the copy is a field of, or, when
    /// `statement` makes the copy on every path, in one of `rest`, the
    /// statements after it, up to one that gives the local a new value.
    fn useAfter(l: *const Local, arena: Allocator, t: Types, copy: Copy, statement: Node.Index, rest: []const Node.Index) Allocator.Error!?Use {
        const tree = t.tree;
        if (copy.literal) |literal| {
            var buffer: [2]Node.Index = undefined;
            for (tree.fullStructInit(&buffer, literal).?.ast.fields) |field| {
                if (tree.firstToken(field) <= tree.firstToken(copy.value)) continue;
                if (l.useIn(t, field)) |use| return use;
            }
        }
        if (!madeBy(tree, statement, copy.value)) return null;
        var left = l.*;
        left.takers = try l.takers.clone(arena);
        var after = rest;
        while (left.firstNamed(t, after)) |at| : (after = after[at + 1 ..]) {
            const next = after[at];
            if (left.renews(tree, next)) return null;
            if (left.useIn(t, next)) |use| return use;
            left.release(tree, next);
        }
        return null;
    }

    /// The first of `statements` that mentions the local or a name that
    /// holds its allocator.
    fn firstNamed(l: *const Local, t: Types, statements: []const Node.Index) ?usize {
        var naming = t.mentioning(statements, l.name);
        var first = naming.next();
        for (l.takers.items) |taker| {
            naming = t.mentioning(statements, taker);
            const at = naming.next() orelse continue;
            if (first == null or at < first.?) first = at;
        }
        return first;
    }

    /// Forgets the takers that `statement`, no use of the original, gives
    /// another allocator (`a = r.arena.allocator();`, #472).
    fn release(l: *Local, tree: *const Ast, statement: Node.Index) void {
        var stores = syntax.stores(tree, statement);
        while (stores.next()) |store| {
            var i = l.takers.items.len;
            while (i > 0) {
                i -= 1;
                if (syntax.isName(tree, store.place, l.takers.items[i])) _ = l.takers.swapRemove(i);
            }
        }
    }

    /// A use of the original: the call that holds it, and what it uses.
    const Use = struct { call: Node.Index, through: []const u8 };

    /// The first use of the original in `node`, outside a `defer` or
    /// `errdefer`: an allocator taken from it, or `name.allocator()`.
    fn useIn(l: *const Local, t: Types, node: Node.Index) ?Use {
        const tree = t.tree;
        const within = t.within(node, .no_defers);
        var nodes = within;
        while (nodes.next()) |n| {
            if (l.isTaking(tree, n)) return .{ .call = callAround(tree, within, n), .through = tree.getNodeSource(n) };
            if (tree.nodeTag(n) != .identifier or isTarget(t, n)) continue;
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            for (l.takers.items) |taker| if (std.mem.eql(u8, name, taker)) {
                return .{ .call = callAround(tree, within, n), .through = taker };
            };
        }
        return null;
    }

    /// Whether `statement` gives the local a new value whole
    /// (`arena = .init(gpa);`), after which it is no longer what was
    /// copied.
    fn renews(l: *const Local, tree: *const Ast, statement: Node.Index) bool {
        return syntax.assigns(tree, statement, l.name);
    }
};

/// Whether `statement` makes the copy `value` on every path: it is the
/// value of the assignment or the initializer `statement` is, or a field
/// of a literal that is, through literals only
/// (`records = .{ .inner = .{ .arena = arena } };`).
fn madeBy(tree: *const Ast, statement: Node.Index, value: Node.Index) bool {
    const top = if (tree.fullVarDecl(statement)) |decl|
        decl.ast.init_node.unwrap() orelse return false
    else if (tree.nodeTag(statement) == .assign)
        tree.nodeData(statement).node_and_node[1]
    else
        return false;
    return holds(tree, top, value);
}

/// Whether `node` is `value`, or a struct literal holding it as a field,
/// through literals only.
fn holds(tree: *const Ast, node: Node.Index, value: Node.Index) bool {
    if (node == value) return true;
    var buffer: [2]Node.Index = undefined;
    const literal = tree.fullStructInit(&buffer, node) orelse return false;
    for (literal.ast.fields) |field| if (holds(tree, field, value)) return true;
    return false;
}

/// Whether `node`, a name, is what an assignment gives a new value.
fn isTarget(t: Types, node: Node.Index) bool {
    var stores = syntax.stores(t.tree, t.parents[@backingInt(node)].unwrap() orelse return false);
    while (stores.next()) |store| if (store.place == node) return true;
    return false;
}

/// The innermost of the calls `within` that holds `use`, an identifier, as
/// its receiver or an argument: `keysOf(a)`, `a.alloc(u8, n)`. `use`
/// itself when none does.
fn callAround(tree: *const Ast, within: Within, use: Node.Index) Node.Index {
    var best = use;
    var nodes = within;
    while (nodes.next()) |n| {
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, n) orelse continue;
        if (!callHolds(tree, call, use)) continue;
        if (best == use or tree.firstToken(n) > tree.firstToken(best)) best = n;
    }
    return best;
}

/// Whether `use` is `call`'s receiver or one of its arguments, through
/// `&`, `.*` and parentheses.
fn callHolds(tree: *const Ast, call: Ast.full.Call, use: Node.Index) bool {
    if (tree.nodeTag(call.ast.fn_expr) == .field_access and syntax.stripped(tree, tree.nodeData(call.ast.fn_expr).node_and_token[0]) == use) return true;
    for (call.ast.params) |param| if (syntax.stripped(tree, param) == use) return true;
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col local -> use through`, in source order.
fn expectStale(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const s = finding.detail.stale;
        try out.writer.print("{d}:{d} {s} -> {s} through {s}{s}\n", .{ loc.line + 1, loc.column + 1, s.local, s.use, s.through, if (s.arena) "" else " (fixed)" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "an allocator copied by value, then allocated from through the original (#338)" {
    try expectStale(
        \\fn build(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); errdefer arena.deinit(); const a = arena.allocator(); return .{ .arena = arena, .keys = try keysOf(a) }; }
        \\fn spread(gpa: Allocator) !Records { var arena = std.heap.ArenaAllocator.init(gpa); const a = arena.allocator(); var r: Records = undefined; r.arena = arena; r.keys = try a.alloc(u64, 4); return r; }
        \\fn fixed(buf: []u8) !Pair { var fba: FixedBufferAllocator = .init(buf); const a = fba.allocator(); var copy = fba; const x = try a.alloc(u8, 4); return .{ .fba = copy, .x = x }; }
        \\fn direct(gpa: Allocator) !Records { var arena = heap.ArenaAllocator.init(gpa); const r: Records = .{ .arena = arena, .keys = try arena.allocator().alloc(u64, 4) }; return r; }
        \\fn stored(gpa: Allocator) Records { var arena: ArenaAllocator = .init(gpa); return .{ .arena = arena, .gpa = arena.allocator() }; }
        \\fn nested(gpa: Allocator) !Outer { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); var o: Outer = undefined; o = .{ .inner = .{ .arena = arena } }; try fill(&o, a); return o; }
    ,
        \\1:159 arena -> keysOf(a) through a
        \\2:152 arena -> a.alloc(u64, 4) through a
        \\3:111 fba -> a.alloc(u8, 4) through a (fixed)
        \\4:112 arena -> arena.allocator().alloc(u64, 4) through arena.allocator()
        \\5:96 arena -> arena.allocator() through arena.allocator()
        \\6:168 arena -> fill(&o, a) through a
        \\
    );
}

test "not reported: copied last or after the use, a defer, a new value, a branch, by value to a call, its state, another method, another type" {
    try expectStale(
        \\fn last(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); errdefer arena.deinit(); const a = arena.allocator(); const keys = try keysOf(a); return .{ .arena = arena, .keys = keys }; }
        \\fn throughCopy(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); var r: Records = .{ .arena = arena, .keys = &.{} }; r.keys = try r.arena.allocator().alloc(u64, 4); return r; }
        \\fn deferred(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); var r: Records = undefined; r.arena = arena; defer a.free(scratch); return r; }
        \\fn renewed(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); var r: Records = undefined; r.arena = arena; arena = .init(gpa); _ = try a.alloc(u8, 1); return r; }
        \\fn branch(gpa: Allocator, keep: bool) !?Records { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); if (keep) { return .{ .arena = arena }; } _ = try a.alloc(u8, 1); arena.deinit(); return null; }
        \\fn handed(gpa: Allocator) !void { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); consume(arena); _ = try a.alloc(u8, 1); }
        \\fn state(gpa: Allocator) !void { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); const saved = arena.state; _ = try a.alloc(u8, 1); arena.state = saved; }
        \\fn other(gpa: Allocator) !void { var pool: Pool = .init(gpa); const a = pool.allocator(); var copy = pool; _ = try a.alloc(u8, 1); copy.deinit(); }
        \\fn discarded(gpa: Allocator) !void { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); _ = arena; _ = try a.alloc(u8, 1); }
        \\fn before(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); return .{ .keys = try keysOf(a), .arena = arena }; }
        \\fn queried(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); var r: Records = undefined; r.arena = arena; std.debug.print("{d}", .{arena.queryCapacity()}); return r; }
    , "");
}

test "not reported: the original given a new value by a destructuring (#490)" {
    try expectStale(
        \\fn anew(gpa: Allocator) !T { var arena: std.heap.ArenaAllocator = .init(gpa); const t: T = .{ .arena = arena }; arena, const n = .{ .init(gpa), 1 }; use(try arena.allocator().alloc(u8, n)); return t; }
    , "");
}

test "the allocator's name set again, from the copy or from the original (#472)" {
    try expectStale(
        \\fn again(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); var a = arena.allocator(); var r: Records = .{ .arena = arena }; a = r.arena.allocator(); r.keys = try a.alloc(u64, 4); return r; }
        \\fn wrapped(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); var a = arena.allocator(); var r: Records = .{ .arena = arena }; a = logged(a); r.keys = try a.alloc(u64, 4); return r; }
        \\fn early(gpa: Allocator) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); var a = arena.allocator(); var r: Records = .{ .arena = arena }; r.keys = try a.alloc(u64, 4); a = r.arena.allocator(); return r; }
        \\fn sometimes(gpa: Allocator, b: bool) !Records { var arena: std.heap.ArenaAllocator = .init(gpa); var a = arena.allocator(); var r: Records = .{ .arena = arena }; if (b) a = r.arena.allocator(); r.keys = try a.alloc(u64, 4); return r; }
    ,
        \\2:144 arena -> logged(a) through a
        \\3:142 arena -> a.alloc(u64, 4) through a
        \\4:155 arena -> a.alloc(u64, 4) through a
        \\
    );
}

test "a fixed buffer's copy put back rewinds it; an arena's leaks, and another's value is no rewind (#472)" {
    try expectStale(
        \\fn rewind(buf: []u8) !void { var fba: std.heap.FixedBufferAllocator = .init(buf); const a = fba.allocator(); const saved = fba; _ = a.alloc(u8, 64) catch { fba = saved; return; }; }
        \\fn kept(p: *P, buf: []u8) !void { var fba: std.heap.FixedBufferAllocator = .init(buf); const a = fba.allocator(); p.saved = fba; defer fba = p.saved; _ = try a.alloc(u8, 64); }
        \\fn arenas(gpa: Allocator) !void { var arena: std.heap.ArenaAllocator = .init(gpa); const a = arena.allocator(); const saved = arena; _ = try a.alloc(u8, 64); arena = saved; }
        \\fn another(buf: []u8, other: anytype) !void { var fba: std.heap.FixedBufferAllocator = .init(buf); const a = fba.allocator(); const saved = fba; _ = try a.alloc(u8, 64); fba = other; use(saved); }
    ,
        \\3:127 arena -> a.alloc(u8, 64) through a
        \\4:141 fba -> a.alloc(u8, 64) through a (fixed)
        \\
    );
}
