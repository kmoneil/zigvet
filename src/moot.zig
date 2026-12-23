//! Rule forty-two, moot: a saturating `-|` or `+|` after an assert that
//! rules out the case it saturates in.
//!
//!     std.debug.assert(found != 0);
//!     return @intCast(found -| 1);
//!
//! `found -| 1` is written so that 0 stays 0, and the assert before it
//! says 0 never comes. The two contradict each other, and the saturation
//! loses in every build mode (#390). In Debug and ReleaseSafe the assert
//! panics, so the saturating case is never reached. In ReleaseFast and
//! ReleaseSmall the assert is `unreachable`, a promise to the optimizer,
//! which keeps it by dropping the saturation: a 0 there wraps, to 255 of
//! a `u8`, where the operator says 0. Whoever wrote `-|` to be safe in a
//! build without safety gets the wrapped value there.
//!
//! What is reported is `x -| k` or `x -|= k` after a test that `x` is at
//! least `k` (`x != 0` for `k` of 1, `x > 0`, `x >= k`), and `x +| 1` or
//! `x +|= 1` after one that `x` is below its type's maximum
//! (`x != std.math.maxInt(T)`, `x < maxInt(T)`), or `x +| k` after
//! `x <= maxInt(T) - k`. The test is an assert, `std.debug.assert(...)`
//! or an `assert` named so, one of the terms of an `and` in it, or an
//! `if (...) unreachable;`, its condition or one term of an `or` in it the
//! other way round (`if (x == 0) unreachable;`). It is a statement before
//! the operation in a block around it, in the same function. `x` is a
//! name or a place reached from one (`self.count`), compared by its
//! tokens.
//!
//! Not reported: anything assigned to `x`, or its address taken, between
//! the test and the operation, or anywhere in a loop around the operation
//! and not the test; any call between them for a place that is not a
//! name, which may change it; `x != 0` before `x -| 1` where `x` is shown
//! signed, which saturates at its type's minimum and not at 0; a signed
//! `x` before `x -| k` or `x +| k` with `k` not a number; an `assert` the
//! file declares itself, which may check in every build; a test in
//! another block, or after the operation; and a test block.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");
const Types = types.Types;
const wrap = @import("wrap.zig");

/// Appends a finding for every saturating `-|` or `+|` whose saturating
/// case an assert before it rules out. Everything is allocated with
/// `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var t: ?Types = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const up = saturatesUp(tree.nodeTag(node)) orelse continue;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        const operand = ints.unparen(tree, lhs);
        if (!isPlace(tree, operand)) continue;
        if (t == null) t = try .init(arena, tree);
        const function = wrap.enclosingFn(tree, t.?.parents, node) orelse continue;
        const signed = ints.signOf(t.?, operand, 0) == .signed;
        const sat: Saturating = .{ .node = node, .operand = operand, .amount = ints.unparen(tree, rhs), .up = up, .signed = signed };
        const ruled = ruledOut(t.?, sat) orelse continue;
        if (wrap.changedBetween(tree, t.?.parents, function, ruled.statement, node, operand, null)) continue;
        if (tree.nodeTag(operand) != .identifier and calledBetween(tree, ruled.statement, node)) continue;
        const operator = tree.tokenSlice(tree.nodeMainToken(node));
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.nodeMainToken(node)),
            .hint = try hint(arena, operator, ruled.unreachable_if),
            .detail = .{ .moot = .{
                .expression = tree.getNodeSource(node),
                .operator = operator,
                .condition = tree.getNodeSource(ruled.condition),
                .line = report.location(tree.source, tree.tokenStart(tree.firstToken(ruled.statement))).line + 1,
                .unreachable_if = ruled.unreachable_if,
                .up = up,
            } },
        });
    }
}

/// The fix: the plain operator under the assert, or the saturation with
/// no assert.
fn hint(arena: Allocator, operator: []const u8, unreachable_if: bool) Allocator.Error![]const u8 {
    const plain = try std.mem.replaceOwned(u8, arena, operator, "|", "");
    const promise = if (unreachable_if) "the `unreachable`" else "the assert";
    return arena.print("keep {s} and write `{s}`, which says the same in a build with safety, or drop {s} and keep `{s}` (or handle the case with an `if`), so that a build without safety computes what `{s}` says", .{ promise, plain, promise, operator, operator });
}

/// Whether `tag` is a saturating `+|` or `+|=` (true), which stops at the
/// type's maximum, or `-|` or `-|=` (false), which stops at 0; null for
/// any other.
fn saturatesUp(tag: Node.Tag) ?bool {
    return switch (tag) {
        .add_sat, .assign_add_sat => true,
        .sub_sat, .assign_sub_sat => false,
        else => null,
    };
}

/// A saturating operation: `operand -| amount` or `operand +| amount`.
const Saturating = struct {
    node: Node.Index,
    operand: Node.Index,
    amount: Node.Index,
    /// Whether it is `+|`, which stops at the type's maximum.
    up: bool,
    /// Whether the operand is shown signed: then `-| 1` stops at the
    /// type's minimum, not 0, and a `k` that is no number may be below 0.
    signed: bool,
};

/// The test that rules a saturating case out, and the statement it is.
const Ruled = struct {
    statement: Node.Index,
    /// The comparison, as written: `found != 0` of the assert, or
    /// `found == 0` of `if (found == 0) unreachable;`.
    condition: Node.Index,
    unreachable_if: bool,
};

/// The nearest test before `sat`, in a block around it in the same
/// function, that rules out the case it saturates in.
fn ruledOut(t: Types, sat: Saturating) ?Ruled {
    const tree = t.tree;
    var child = sat.node;
    var up = t.parents[@backingInt(sat.node)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        switch (tree.nodeTag(parent)) {
            .fn_decl, .test_decl => return null,
            else => {},
        }
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, parent) orelse continue;
        const at = std.mem.findScalar(Node.Index, statements, child) orelse continue;
        var before = at;
        while (before > 0) {
            before -= 1;
            if (rules(t, statements[before], sat)) |ruled| return ruled;
        }
    }
    return null;
}

/// `statement` as a test that rules out the case `sat` saturates in: an
/// assert of a condition, or `if (...) unreachable;`.
fn rules(t: Types, statement: Node.Index, sat: Saturating) ?Ruled {
    const tree = t.tree;
    var s = statement;
    if (tree.nodeTag(s) == .@"comptime") s = tree.nodeData(s).node;
    if (asserted(t, s)) |condition| {
        const term = holding(tree, condition, .bool_and, false, sat) orelse return null;
        return .{ .statement = statement, .condition = term, .unreachable_if = false };
    }
    const full = tree.fullIf(s) orelse return null;
    if (full.ast.else_expr != .none or !isUnreachable(tree, full.ast.then_expr)) return null;
    const term = holding(tree, full.ast.cond_expr, .bool_or, true, sat) orelse return null;
    return .{ .statement = statement, .condition = term, .unreachable_if = true };
}

/// The condition `node` asserts, when it is a call of `assert` through
/// any namespace (`std.debug.assert(c)`, `assert(c)`) with one argument,
/// and not of a function the file declares, which may check in every
/// build.
fn asserted(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (call.ast.params.len != 1) return null;
    const name = switch (tree.nodeTag(call.ast.fn_expr)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr)),
        .field_access => tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]),
        else => return null,
    };
    if (!std.mem.eql(u8, name, "assert")) return null;
    if (t.callee(call.ast.fn_expr) != null) return null;
    return call.ast.params[0];
}

/// Whether `node` is `unreachable`, alone or the one statement of a block.
fn isUnreachable(tree: *const Ast, node: Node.Index) bool {
    const n = ints.unparen(tree, node);
    if (tree.nodeTag(n) == .unreachable_literal) return true;
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, n) orelse return false;
    return statements.len == 1 and tree.nodeTag(statements[0]) == .unreachable_literal;
}

/// The term of `condition`, split at `join` (`and` of an assert, `or` of
/// an `if` before `unreachable`), that rules out `sat`'s saturating case;
/// `negated` for an `if`'s, which holds the other way round.
fn holding(tree: *const Ast, condition: Node.Index, join: Node.Tag, negated: bool, sat: Saturating) ?Node.Index {
    const n = ints.unparen(tree, condition);
    if (tree.nodeTag(n) == join) {
        const lhs, const rhs = tree.nodeData(n).node_and_node;
        return holding(tree, lhs, join, negated, sat) orelse holding(tree, rhs, join, negated, sat);
    }
    var rel = Rel.of(tree.nodeTag(n)) orelse return null;
    if (negated) rel = rel.negate();
    const lhs, const rhs = tree.nodeData(n).node_and_node;
    const a = ints.unparen(tree, lhs);
    const b = ints.unparen(tree, rhs);
    if (wrap.sameTokens(tree, a, sat.operand) and bounds(tree, rel, b, sat)) return n;
    if (wrap.sameTokens(tree, b, sat.operand) and bounds(tree, rel.flip(), a, sat)) return n;
    return null;
}

/// A comparison, with the operand on its left.
const Rel = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,

    fn of(tag: Node.Tag) ?Rel {
        return switch (tag) {
            .equal_equal => .eq,
            .bang_equal => .ne,
            .less_than => .lt,
            .less_or_equal => .le,
            .greater_than => .gt,
            .greater_or_equal => .ge,
            else => null,
        };
    }

    /// What holds when the comparison does not.
    fn negate(r: Rel) Rel {
        return switch (r) {
            .eq => .ne,
            .ne => .eq,
            .lt => .ge,
            .ge => .lt,
            .le => .gt,
            .gt => .le,
        };
    }

    /// The same comparison with its sides swapped.
    fn flip(r: Rel) Rel {
        return switch (r) {
            .eq, .ne => r,
            .lt => .gt,
            .gt => .lt,
            .le => .ge,
            .ge => .le,
        };
    }
};

/// Whether the operand `rel` `bound` rules out `sat`'s saturating case:
/// for `-| k`, that it is at least `k`; for `+| k`, that it is at most
/// the type's maximum less `k`.
fn bounds(tree: *const Ast, rel: Rel, bound: Node.Index, sat: Saturating) bool {
    if (sat.up) return belowMax(tree, rel, bound, sat);
    if (number(tree, sat.amount)) |k| {
        const m = number(tree, bound) orelse return !sat.signed and wrap.sameTokens(tree, bound, sat.amount) and (rel == .ge or rel == .gt);
        return switch (rel) {
            .ne => !sat.signed and m == 0 and k == 1,
            .gt => m >= k -| 1,
            .ge => m >= k,
            else => false,
        };
    }
    return !sat.signed and (rel == .ge or rel == .gt) and wrap.sameTokens(tree, bound, sat.amount);
}

/// Whether the operand `rel` `bound` leaves room to add `sat`'s amount:
/// `!= maxInt(T)` or `< maxInt(T)` for 1, `<= maxInt(T) - amount` for any
/// amount of an operand not shown signed.
fn belowMax(tree: *const Ast, rel: Rel, bound: Node.Index, sat: Saturating) bool {
    if (number(tree, sat.amount) == 1 and (rel == .ne or rel == .lt) and isMaxInt(tree, bound)) return true;
    if (sat.signed or rel != .le or tree.nodeTag(bound) != .sub) return false;
    const max, const less = tree.nodeData(bound).node_and_node;
    return isMaxInt(tree, ints.unparen(tree, max)) and wrap.sameTokens(tree, ints.unparen(tree, less), sat.amount);
}

/// Whether `node` is a call of `maxInt`, through any namespace.
fn isMaxInt(tree: *const Ast, node: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return false;
    const name = switch (tree.nodeTag(call.ast.fn_expr)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr)),
        .field_access => tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]),
        else => return false,
    };
    return std.mem.eql(u8, name, "maxInt");
}

/// The value of `node` when it is an integer literal.
fn number(tree: *const Ast, node: Node.Index) ?u64 {
    if (tree.nodeTag(node) != .number_literal) return null;
    return std.fmt.parseInt(u64, tree.tokenSlice(tree.nodeMainToken(node)), 0) catch null;
}

/// Whether `node` is a name or a place reached from one through fields
/// or a pointer: what reads the same twice with nothing assigned between.
fn isPlace(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .identifier => true,
        .field_access => isPlace(tree, tree.nodeData(node).node_and_token[0]),
        .deref => isPlace(tree, tree.nodeData(node).node),
        else => false,
    };
}

/// Whether a call is made after `statement` and before `node`, which can
/// change a place reached through a pointer.
fn calledBetween(tree: *const Ast, statement: Node.Index, node: Node.Index) bool {
    const start = tree.lastToken(statement);
    const end = tree.firstToken(node);
    for (0..tree.nodes.len) |i| {
        const n: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(n)) {
            .call_one, .call_one_comma, .call, .call_comma => {},
            else => continue,
        }
        const at = tree.nodeMainToken(n);
        if (at > start and at < end) return true;
    }
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col expression (line n)`, with `unreachable` for an `if`'s.
fn expectMoot(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), &tree, &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const m = finding.detail.moot;
        try out.writer.print("{d}:{d} {s} ({s}, line {d}{s})\n", .{ loc.line + 1, loc.column + 1, m.expression, m.condition, m.line, if (m.unreachable_if) ", unreachable" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a saturating operation after an assert that rules out its saturating case (#390)" {
    try expectMoot(
        \\const assert = std.debug.assert;
        \\fn indexOf(found: u16) u8 { std.debug.assert(found != 0); return @intCast(found -| 1); }
        \\fn greater(n: usize) usize { assert(n > 0); return n -| 1; }
        \\fn atLeast(n: usize, k: usize) usize { std.debug.assert(n >= k); return n -| k; }
        \\fn literal(n: usize) usize { assert(n >= 4); return n -| 4; }
        \\fn larger(n: usize) usize { assert(n > 7); return n -| 8; }
        \\fn flipped(n: usize) usize { assert(0 < n); return n -| 1; }
        \\fn conjunct(n: usize, m: usize) usize { assert(m < 5 and n != 0); return n -| 1; }
        \\fn unreach(n: usize) usize { if (n == 0) unreachable; return n -| 1; }
        \\fn unreachOr(n: usize, m: usize) usize { if (m > 5 or n < 1) unreachable; return n -| 1; }
        \\fn unreachBlock(n: usize) usize { if (n == 0) { unreachable; } return n -| 1; }
        \\fn compound(n: *usize) void { assert(n.* > 0); n.* -|= 1; }
        \\fn field(self: *S) void { assert(self.count != 0); self.count -|= 1; }
        \\fn nested(n: usize, b: bool) usize { assert(n != 0); if (b) { return n -| 1; } return n; }
        \\fn maxed(n: u32) u32 { assert(n != std.math.maxInt(u32)); return n +| 1; }
        \\fn below(n: u32) u32 { std.debug.assert(n < maxInt(u32)); return n +| 1; }
        \\fn room(n: u32, k: u32) u32 { assert(n <= std.math.maxInt(u32) - k); return n +| k; }
        \\fn compt(comptime n: usize) usize { comptime assert(n > 0); return n -| 1; }
        \\fn signedAbove(n: i32) i32 { assert(n > 0); return n -| 1; }
        \\fn high(n: u128) u128 { assert(n > 0xffff_ffff_ffff_ffff); return n -| 1; }
        \\fn highest(n: u128) u128 { assert(n > 0xffff_ffff_ffff_fffe); return n -| 0xffff_ffff_ffff_ffff; }
    ,
        \\2:81 found -| 1 (found != 0, line 2)
        \\3:54 n -| 1 (n > 0, line 3)
        \\4:75 n -| k (n >= k, line 4)
        \\5:55 n -| 4 (n >= 4, line 5)
        \\6:53 n -| 8 (n > 7, line 6)
        \\7:54 n -| 1 (0 < n, line 7)
        \\8:76 n -| 1 (n != 0, line 8)
        \\9:64 n -| 1 (n == 0, line 9, unreachable)
        \\10:84 n -| 1 (n < 1, line 10, unreachable)
        \\11:73 n -| 1 (n == 0, line 11, unreachable)
        \\12:52 n.* -|= 1 (n.* > 0, line 12)
        \\13:63 self.count -|= 1 (self.count != 0, line 13)
        \\14:72 n -| 1 (n != 0, line 14)
        \\15:68 n +| 1 (n != std.math.maxInt(u32), line 15)
        \\16:68 n +| 1 (n < maxInt(u32), line 16)
        \\17:79 n +| k (n <= std.math.maxInt(u32) - k, line 17)
        \\18:70 n -| 1 (n > 0, line 18)
        \\19:54 n -| 1 (n > 0, line 19)
        \\20:69 n -| 1 (n > 0xffff_ffff_ffff_ffff, line 20)
        \\21:72 n -| 0xffff_ffff_ffff_ffff (n > 0xffff_ffff_ffff_fffe, line 21)
        \\
    );
}

test "not moot: changed between, after, another block or operand, a case left open, a signed zero" {
    try expectMoot(
        \\const assert = std.debug.assert;
        \\fn signed(n: i32) i32 { assert(n != 0); return n -| 1; }
        \\fn assigned(n: usize, m: usize) usize { var x = n; assert(x != 0); x = m; return x -| 1; }
        \\fn addressed(n: usize) usize { var x = n; assert(x != 0); bump(&x); return x -| 1; }
        \\fn looped(n: usize) void { var x = n; assert(x > 0); while (more()) { use(x -| 1); x -= 1; } }
        \\fn called(self: *S) usize { assert(self.count != 0); self.shrink(); return self.count -| 1; }
        \\fn after(n: usize) usize { const r = n -| 1; assert(n != 0); return r; }
        \\fn otherBlock(n: usize, b: bool) usize { if (b) { assert(n != 0); } return n -| 1; }
        \\fn otherOperand(n: usize, m: usize) usize { assert(m != 0); return n -| 1; }
        \\fn smaller(n: usize) usize { assert(n >= 1); return n -| 2; }
        \\fn notAbove(n: usize) usize { assert(n > 6); return n -| 8; }
        \\fn notMax(n: u32) u32 { assert(n != 0); return n +| 1; }
        \\fn notTwo(n: u32) u32 { assert(n != std.math.maxInt(u32)); return n +| 2; }
        \\fn otherRoom(n: u32, k: u32, j: u32) u32 { assert(n <= std.math.maxInt(u32) - j); return n +| k; }
        \\fn orAssert(n: usize, b: bool) usize { assert(b or n != 0); return n -| 1; }
        \\fn andUnreach(n: usize, b: bool) usize { if (b and n == 0) unreachable; return n -| 1; }
        \\fn withElse(n: usize) usize { if (n == 0) unreachable else use(n); return n -| 1; }
        \\fn otherThen(n: usize) usize { if (n == 0) return 0; return n -| 1; }
        \\fn expected(n: usize) !usize { try std.testing.expect(n != 0); return n -| 1; }
        \\fn wrapping(n: usize) usize { assert(n != 0); return n -% 1; }
        \\fn plain(n: usize) usize { assert(n != 0); return n - 1; }
        \\fn sum(n: usize, m: usize) usize { assert(n + m != 0); return n + m -| 1; }
        \\fn equal(n: usize) usize { assert(n == 0); return n -| 1; }
        \\fn atMost(n: usize) usize { assert(n <= 5); return n -| 1; }
        \\fn signedLeft(n: i32, k: i32) i32 { assert(n >= k); return n -| k; }
        \\fn twoArgs(n: usize) usize { assert(n != 0, "n"); return n -| 1; }
        \\fn notOne(n: usize) usize { assert(n != 0); return n -| 2; }
        \\fn ifNonzero(n: usize) usize { if (n != 0) unreachable; return n -| 1; }
        \\fn checked(n: usize) usize { check(n != 0); return n -| 1; }
        \\test "a test's" { assert(n != 0); _ = n -| 1; }
    , "");
}

test "not moot: an assert the file declares, which may check in every build" {
    try expectMoot(
        \\fn assert(ok: bool) void { if (!ok) @panic("checked in every build"); }
        \\fn own(n: usize) usize { assert(n != 0); return n -| 1; }
    , "");
}
