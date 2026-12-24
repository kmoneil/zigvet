//! Rule forty-four, shallow: an `errdefer` that destroys a box made with
//! `create`, armed while something filled into the box with the same
//! allocator can still be left behind by a later failure.
//!
//!     const t = try gpa.create(Tree);
//!     errdefer gpa.destroy(t);
//!     t.* = try Tree.build(gpa);
//!     try check(gpa); // fails: the errdefer frees the box, not t's arena
//!
//! `gpa.destroy(t)` frees the memory `create` made for the `Tree`, and only
//! that: what `Tree.build` allocated and put in it, an arena, a list, a
//! copied name, is reached only through the box. When `check` fails, the
//! errdefer runs, the box is freed, and everything the value owns leaks.
//! It compiles clean in every build mode and goes wrong only when the step
//! after the fill fails, the path tests seldom take; the debugging
//! allocator says "leaked" only in a test that makes that step fail
//! (#396). The fix is an `errdefer` that releases what the value holds,
//! right after the fill (`errdefer t.deinit();`): errdefers run in reverse,
//! so it runs before the destroy.
//!
//! What is reported is a statement of a block, after `errdefer A.destroy(p)`
//! or `errdefer A.free(p)` in it, with `p` a name, and after a statement
//! there that fills the box or a field of it, `p.* = try f(...)` or `p.x =
//! try f(...)`, where the call is given the same allocator `A`, as an
//! argument (`Tree.build(gpa)`) or as what it is called on (`gpa.dupe(u8,
//! name)`): the first point after the fill, in the block, that makes the
//! function fail, a `try` or a `return error.X`. A fill given the allocator
//! nearly always owns memory from it. The report is on what fails, and
//! when a `defer` or `errdefer` naming `p` is written after it, the hint
//! says to move that up (Roc's checker, which arms `errdefer
//! checker.deinit();` only after a loop of steps that can fail).
//!
//! Not reported: a `defer` or `errdefer` between the box's and the failure
//! that names `p` (`errdefer t.deinit();`, `errdefer gpa.free(p.name)`),
//! which releases what it holds, or a release of that on the way to the
//! failure (`if (bad) { t.deinit(); return error.Bad; }`, #491); a fill
//! not given the allocator, or not under `try`; an allocator with `arena`
//! in its name, which frees all it made at once; and code in a `test`
//! block, where a failure ends the test.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const kept = @import("kept.zig");
const paths = @import("paths.zig");
const refill = @import("refill.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const unlock = @import("unlock.zig");

/// Appends a finding for every failure that leaves what was filled into a
/// box behind, with only the box freed. Everything is allocated with
/// `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        for (statements, 0..) |statement, at| {
            const box = boxRelease(tree, statement) orelse continue;
            const fill = filled(t, statements[at + 1 ..], box) orelse continue;
            if (t.inTest(statement)) continue;
            const after = statements[at + 1 + fill.at + 1 ..];
            const point, const failing = failsAfter(t, after, box) orelse continue;
            try findings.append(arena, .{
                .offset = tree.tokenStart(tree.firstToken(point)),
                .hint = try hintFor(arena, t, after[failing + 1 ..], box, fill),
                .detail = .{ .shallow = .{
                    .box = box.name,
                    .release = tree.getNodeSource(box.call),
                    .fill = tree.getNodeSource(fill.function),
                    .place = tree.getNodeSource(fill.place),
                    .fails = try kept.failureText(arena, t, point),
                } },
            });
        }
    }
}

/// An `errdefer A.destroy(p)` or `errdefer A.free(p)`: the call, the
/// allocator `A` and the name `p`.
const Box = struct { call: Node.Index, allocator: Node.Index, name: []const u8 };

/// `statement` as `Box` reads it, with an allocator that is not an arena.
fn boxRelease(tree: *const Ast, statement: Node.Index) ?Box {
    if (tree.nodeTag(statement) != .@"errdefer") return null;
    const deferred = tree.nodeData(statement).node;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, deferred) orelse return null;
    if (call.ast.params.len != 1 or tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const allocator, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    const name = tree.tokenSlice(method);
    if (!std.mem.eql(u8, name, "destroy") and !std.mem.eql(u8, name, "free")) return null;
    if (std.ascii.findIgnoreCase(tree.getNodeSource(allocator), "arena") != null) return null;
    const operand = call.ast.params[0];
    if (tree.nodeTag(operand) != .identifier) return null;
    return .{ .call = deferred, .allocator = allocator, .name = tree.tokenSlice(tree.nodeMainToken(operand)) };
}

/// The first of `statements` that fills `box`, or a field of it, with what
/// a call given its allocator makes: `p.* = try f(..., A, ...)` or `p.x =
/// try f(..., A, ...)`. Null when a `defer` or `errdefer` naming `p` comes first.
/// A fill: its statement's place, the function it calls, and the place it
/// stores to, `p.*` or a field of `p`.
const Fill = struct { at: usize, function: Node.Index, place: Node.Index };

fn filled(t: Types, statements: []const Node.Index, box: Box) ?Fill {
    const tree = t.tree;
    var naming = t.mentioning(statements, box.name);
    while (naming.next()) |at| {
        const statement = statements[at];
        if (releases(tree, statement, box.name)) return null;
        if (tree.nodeTag(statement) != .assign) continue;
        const place, const value = tree.nodeData(statement).node_and_node;
        if (!intoBox(tree, place, box.name) or tree.nodeTag(value) != .@"try") continue;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, tree.nodeData(value).node) orelse continue;
        if (givenAllocator(tree, call, box.allocator)) return .{ .at = at, .function = call.ast.fn_expr, .place = place };
    }
    return null;
}

/// Whether `place` is `p.*` or a field of `p`, with `p` named `name`.
fn intoBox(tree: *const Ast, place: Node.Index, name: []const u8) bool {
    return switch (tree.nodeTag(place)) {
        .deref => syntax.isName(tree, tree.nodeData(place).node, name),
        .field_access => syntax.isName(tree, tree.nodeData(place).node_and_token[0], name),
        else => false,
    };
}

/// Whether `call` is given `allocator`, the same tokens, as an argument or
/// as what it is called on.
fn givenAllocator(tree: *const Ast, call: Ast.full.Call, allocator: Node.Index) bool {
    for (call.ast.params) |arg| if (syntax.sameTokens(tree, arg, allocator)) return true;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    return syntax.sameTokens(tree, tree.nodeData(call.ast.fn_expr).node_and_token[0], allocator);
}

/// The first point in `statements` that makes the function fail, before
/// any release of what the box holds, and the place of the statement it
/// is in.
fn failsAfter(t: types.Types, statements: []const Node.Index, box: Box) ?struct { Node.Index, usize } {
    const tree = t.tree;
    for (statements, 0..) |statement, at| {
        if (releases(tree, statement, box.name) or empties(t, statement, box.name)) return null;
        var first: ?Node.Index = null;
        var nodes = t.within(statement, .no_defers);
        while (nodes.next()) |node| {
            if (first) |f| if (tree.nodeMainToken(f) <= tree.nodeMainToken(node)) continue;
            if (kept.fails(t, node) and !emptiedBefore(t, node, statement, box.name)) first = node;
        }
        if (first) |point| return .{ point, at };
    }
    return null;
}

/// Whether, on the way from `statement` down to `node`, what the box
/// `name` holds is released, or a `defer` or `errdefer` armed that does:
/// `if (bad) { t.deinit(); return error.Bad; }` (#491).
fn emptiedBefore(t: types.Types, node: Node.Index, statement: Node.Index, name: []const u8) bool {
    var earlier = paths.before(t, node, statement);
    while (earlier.next()) |s| if (releases(t.tree, s, name) or empties(t, s, name)) return true;
    return false;
}

/// Whether `statement` releases what the box `name` holds: `t.deinit()`,
/// `gpa.free(t.name)`. Not the box itself, `gpa.destroy(t)`.
fn empties(t: types.Types, statement: Node.Index, name: []const u8) bool {
    const tree = t.tree;
    const call, const operand = refill.releaseCall(t, statement) orelse return false;
    const root = kept.rootOf(tree, operand) orelse return false;
    return syntax.isName(tree, root, name) and (root != operand or refill.deinits(tree, call, operand));
}

/// What to do about `box`, with `later` the statements after the one that
/// fails: move up a `defer` or `errdefer` written there that names it, or
/// write one right after the fill.
fn hintFor(arena: Allocator, t: Types, later: []const Node.Index, box: Box, fill: Fill) Allocator.Error![]const u8 {
    const tree = t.tree;
    var naming = t.mentioning(later, box.name);
    while (naming.next()) |at| {
        const statement = later[at];
        if (!releases(tree, statement, box.name)) continue;
        return arena.print("move `{s};` up to right after the fill, so a failure before it cannot skip it", .{tree.getNodeSource(statement)});
    }
    const holder = if (tree.nodeTag(fill.place) == .deref) box.name else tree.getNodeSource(fill.place);
    const how = if (try releaseOf(arena, t, box, fill, holder)) |release| try arena.print(" (`errdefer {s};`)", .{release}) else "";
    return arena.print("release what `{s}` holds in an `errdefer` right after the fill{s}, which runs before `{s}`", .{ holder, how, tree.getNodeSource(box.call) });
}

/// How `holder`, what was filled, is released, when its type shows it: a
/// slice or a pointer goes back to the allocator, and a type of the file's
/// is `deinit`ed as it declares that (#471).
fn releaseOf(arena: Allocator, t: Types, box: Box, fill: Fill, holder: []const u8) Allocator.Error!?[]const u8 {
    const tree = t.tree;
    const made = if (t.callee(fill.function)) |found| if (types.returned(tree, found[0])) |of| types.payload(tree, of) orelse of else null else null;
    const type_expr = t.aliased(t.typeOf(fill.place, 0) orelse made orelse return null);
    const allocator = tree.getNodeSource(box.allocator);
    if (tree.fullPtrType(type_expr)) |pointer| {
        return try arena.print("{s}.{s}({s})", .{ allocator, if (pointer.size == .slice) "free" else "destroy", holder });
    }
    const container = t.containerOf(type_expr, 0) orelse return null;
    const fn_decl = t.member(container, .function, "deinit") orelse return null;
    var buffer: [1]Node.Index = undefined;
    return switch (tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?.ast.params.len) {
        1 => try arena.print("{s}.deinit()", .{holder}),
        2 => try arena.print("{s}.deinit({s})", .{ holder, allocator }),
        else => null,
    };
}

/// Whether `statement` is a `defer` or `errdefer` whose expression names
/// `name`.
fn releases(tree: *const Ast, statement: Node.Index, name: []const u8) bool {
    switch (tree.nodeTag(statement)) {
        .@"defer", .@"errdefer" => {},
        else => return false,
    }
    const deferred = tree.nodeData(statement).node;
    for (tree.firstToken(deferred)..tree.lastToken(deferred) + 1) |token| {
        if (tree.tokenTag(@intCast(token)) == .identifier and std.mem.eql(u8, tree.tokenSlice(@intCast(token)), name)) return true;
    }
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col box <- fill into place, fails`, in source order, with `move it up` when
/// the hint says to move a release written too late.
fn expectShallow(source: [:0]const u8, expected: []const u8) !void {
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
        const s = finding.detail.shallow;
        try out.writer.print("{d}:{d} {s} <- {s} into {s}, {s}{s}\n", .{ loc.line + 1, loc.column + 1, s.box, s.fill, s.place, s.fails, if (std.mem.startsWith(u8, finding.hint, "move")) ", move it up" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a failure after a fill given the allocator, with only the box freed (#396)" {
    try expectShallow(
        \\fn make(gpa: Allocator) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    {
        \\        errdefer gpa.destroy(t);
        \\        t.* = try Tree.build(gpa);
        \\        try check(gpa);
        \\    }
        \\    return t;
        \\}
        \\fn flat(self: *App, s: []const u8) !*[]u8 {
        \\    const p = try self.gpa.create([]u8);
        \\    errdefer self.gpa.destroy(p);
        \\    p.* = try self.gpa.dupe(u8, s);
        \\    if (s.len == 0) return error.Empty;
        \\    return p;
        \\}
        \\fn later(gpa: Allocator, list: *List) !void {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = try Tree.init(gpa, 4);
        \\    log("made");
        \\    try list.append(gpa, t);
        \\}
        \\fn named(gpa: Allocator, s: []const u8) !*Node {
        \\    const node = try gpa.create(Node);
        \\    errdefer gpa.destroy(node);
        \\    node.name = try gpa.dupe(u8, s);
        \\    try node.children.ensureTotalCapacity(gpa, 4);
        \\    return node;
        \\}
        \\fn tooLate(gpa: Allocator) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = try Tree.build(gpa);
        \\    try t.add(1);
        \\    errdefer t.deinit();
        \\    try check(gpa);
        \\    return t;
        \\}
    ,
        \\6:9 t <- Tree.build into t.*, check fails
        \\14:21 p <- self.gpa.dupe into p.*, it returns error.Empty
        \\22:5 t <- Tree.init into t.*, list.append fails
        \\28:5 node <- gpa.dupe into node.name, node.children.ensureTotalCapacity fails
        \\35:5 t <- Tree.build into t.*, t.add fails, move it up
        \\
    );
}

test "not reported: released after the fill, nothing fails after it, another allocator, an arena, a test" {
    try expectShallow(
        \\fn fixed(gpa: Allocator) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = try Tree.build(gpa);
        \\    errdefer t.deinit();
        \\    try check(gpa);
        \\    return t;
        \\}
        \\fn last(gpa: Allocator) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = try Tree.build(gpa);
        \\    return t;
        \\}
        \\fn other(gpa: Allocator, arena: Allocator) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = try Tree.build(arena);
        \\    try check(gpa);
        \\    return t;
        \\}
        \\fn arenaBox(arena: Allocator) !*Tree {
        \\    const t = try arena.create(Tree);
        \\    errdefer arena.destroy(t);
        \\    t.* = try Tree.build(arena);
        \\    try check(arena);
        \\    return t;
        \\}
        \\fn plain(gpa: Allocator) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = Tree.empty(gpa);
        \\    try check(gpa);
        \\    return t;
        \\}
        \\fn field(gpa: Allocator) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = try Tree.build(gpa);
        \\    errdefer gpa.free(t.name);
        \\    try check(gpa);
        \\    return t;
        \\}
        \\fn namedFreed(gpa: Allocator, s: []const u8) !*Node {
        \\    const node = try gpa.create(Node);
        \\    errdefer gpa.destroy(node);
        \\    node.name = try gpa.dupe(u8, s);
        \\    errdefer gpa.free(node.name);
        \\    try node.children.ensureTotalCapacity(gpa, 4);
        \\    return node;
        \\}
        \\fn local(gpa: Allocator, other: *Tree) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    other.* = try Tree.build(gpa);
        \\    try check(gpa);
        \\    return t;
        \\}
        \\fn listed(gpa: Allocator, all: []Tree) !*Tree {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.index = 0;
        \\    all[t.index] = try Tree.build(gpa);
        \\    try check(gpa);
        \\    return t;
        \\}
        \\test "a failure ends the test" {
        \\    const t = try gpa.create(Tree);
        \\    errdefer gpa.destroy(t);
        \\    t.* = try Tree.build(gpa);
        \\    try check(gpa);
        \\}
    , "");
}

test "not reported: what the box holds released on the way to the failure (#491)" {
    try expectShallow(
        \\fn way(gpa: Allocator, bad: bool) !*T { const t = try gpa.create(T); errdefer gpa.destroy(t); t.* = try fill(gpa); if (bad) { t.deinit(); return error.Bad; } return t; }
        \\fn field(gpa: Allocator, bad: bool) !*T { const t = try gpa.create(T); errdefer gpa.destroy(t); t.name = try dupe(gpa); if (bad) { gpa.free(t.name); return error.Bad; } return t; }
        \\fn block(gpa: Allocator) !*T { const t = try gpa.create(T); errdefer gpa.destroy(t); t.* = try fill(gpa); { errdefer t.deinit(); try check(t); } return t; }
        \\fn first(gpa: Allocator) !void { const t = try gpa.create(T); errdefer gpa.destroy(t); t.* = try fill(gpa); t.deinit(); try check(t); }
    , "");
}

test "a release of the box alone, or after the failure, or a second failure with none (#491)" {
    try expectShallow(
        \\fn alone(gpa: Allocator, bad: bool) !*T { const t = try gpa.create(T); errdefer gpa.destroy(t); t.* = try fill(gpa); if (bad) { other.deinit(); return error.Bad; } return t; }
        \\fn after(gpa: Allocator, bad: bool) !*T { const t = try gpa.create(T); errdefer gpa.destroy(t); t.* = try fill(gpa); if (bad) { try check(t); t.deinit(); } return t; }
        \\fn second(gpa: Allocator, bad: bool) !*T { const t = try gpa.create(T); errdefer gpa.destroy(t); t.* = try fill(gpa); if (bad) { t.deinit(); return error.Bad; } else try check(t); return t; }
    ,
        \\1:145 t <- fill into t.*, it returns error.Bad
        \\2:129 t <- fill into t.*, check fails
        \\3:167 t <- fill into t.*, check fails
        \\
    );
}
