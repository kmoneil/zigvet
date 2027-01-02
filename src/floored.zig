//! The other half of rule thirty-six, capped: a constant taken from
//! `@max(x, N)`, which Zig computes unsigned though `x` is signed (#574).
//!
//!     return @max(len, 1) - 16;
//!
//! `@max` of a signed integer and a comptime-known bound of 0 or more is
//! never negative, and Zig types it so: `@max(len, 1)`, with `len: i64`, is
//! a `u63`. The constant takes that type too, so `- 16` overflows for every
//! `len` under 16, though every type written down is signed, and the `i64`
//! it is returned as comes too late: a panic in Debug and ReleaseSafe, a
//! number near 2^63 in ReleaseFast.
//!
//! What is reported is a `-` or `-=` of a constant (`capped.constant`, with
//! no type written) that takes the call's result below zero when the call
//! returns its bound, through parentheses and a `+`, `-` or `*` by another:
//! where every argument is a constant of 0 or more or is shown a signed
//! integer (`signed`), straight on the call or on a use of a local that is
//! set to it with no type written.
//!
//! Not reported: a constant no more than the bound (`@max(n, 1) - 1`); a
//! negative bound, or none, which leaves the result signed; an argument the
//! file shows unsigned or a float, or does not show; a result given its
//! type first (`@as(i64, @max(len, 1)) - 16`); a constant with a type
//! written, which the arithmetic takes when it is signed; `-%` and `-|`; a
//! use where a comparison holds the local, or what the call was given, high
//! enough, or may (`Tests`); a use of a `var` once something is stored to
//! it; and arithmetic at comptime, or in `@TypeOf`.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const capped = @import("capped.zig");
const Sizer = capped.Sizer;
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const paths = @import("paths.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// Appends a finding for every constant taken from a `@max` call, or from a
/// local that has its type, that leaves less than zero. Everything is
/// allocated with the arena of `z`.
pub fn check(z: *Sizer, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = z.t.tree;
    var tests: Tests = .{ .z = z };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (!syntax.isBuiltin(tree, node, "@max")) continue;
        if (capped.atComptime(z.t, node)) continue;
        const floor = try Floor.of(z, node) orelse continue;
        if (try below(&tests, floor, node, null)) |past| {
            try findings.append(z.arena, try found(z.arena, tree, floor, past, null));
            continue;
        }
        try onLocal(&tests, floor, findings);
    }
}

/// Appends a finding for every such use of the local that the call is all
/// of with no type written, a `var`'s until something is stored to it.
fn onLocal(tests: *Tests, floor: Floor, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const t = tests.z.t;
    const arena = tests.z.arena;
    const tree = t.tree;
    const decl_node = capped.inferredLocal(t, floor.call) orelse return;
    const decl = tree.fullVarDecl(decl_node).?;
    if (decl.comptime_token != null) return;
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, t.parents[@backingInt(decl_node)].unwrap() orelse return) orelse return;
    var uses: std.ArrayList(Node.Index) = .empty;
    var changes: std.ArrayList(Node.Index) = .empty;
    var nodes = t.naming(statements, tree.tokenSlice(decl.ast.mut_token + 1), .everything);
    while (nodes.next()) |node| {
        if (!isUse(t, node, decl)) continue;
        try uses.append(arena, node);
        const parent = t.parents[@backingInt(node)].unwrap().?;
        if (capped.changes(tree, parent, node)) try changes.append(arena, parent);
    }
    for (uses.items) |use| {
        const past = try below(tests, floor, use, decl) orelse continue;
        if (capped.atComptime(t, use) or stored(t, changes.items, use)) continue;
        try findings.append(arena, try found(arena, tree, floor, past, decl));
    }
}

/// Whether `node` is the local `decl` declares, and not another's name.
fn isUse(t: Types, node: Node.Index, decl: Ast.full.VarDecl) bool {
    const name = t.tree.tokenSlice(decl.ast.mut_token + 1);
    if (!syntax.isName(t.tree, node, name)) return false;
    const own = t.localDecl(node, name) orelse return false;
    return own.ast.mut_token == decl.ast.mut_token;
}

/// Whether one of `changes`, what stores to the local or takes its address,
/// can have run before `use` does, which may then be any number. Taken to
/// be so when there are more than `Tests.most`.
fn stored(t: Types, changes: []const Node.Index, use: Node.Index) bool {
    if (changes.len > Tests.most) return true;
    for (changes) |change| if (capped.runsBefore(t, change, use)) return true;
    return false;
}

/// A `@max` call that Zig types unsigned though what it is given is signed.
const Floor = struct {
    call: Node.Index,
    /// Its arguments that are not constants, all of them signed.
    operands: []const Node.Index,
    /// The type that holds them, when the file shows it.
    type: ?Node.Index,
    /// The least the call can return: the greatest of its constants.
    least: u64,

    /// `call`, a `@max`, when one of its arguments is a constant of 0 or
    /// more, and every other is shown to be a signed integer.
    fn of(z: *Sizer, call: Node.Index) Allocator.Error!?Floor {
        const t = z.t;
        var buffer: [2]Node.Index = undefined;
        var operands: std.ArrayList(Node.Index) = .empty;
        var least: ?u64 = null;
        var all: ?Signed = null;
        for (t.tree.builtinCallParams(&buffer, call).?) |param| {
            if (try bound(z, param)) |value| {
                least = @max(least orelse 0, value);
                continue;
            }
            if (isFixed(t, param)) return null;
            const one = signed(t, param, 0) orelse return null;
            all = if (all) |others| others.with(t.tree, one) else one;
            try operands.append(z.arena, param);
        }
        const of_all = all orelse return null;
        return .{ .call = call, .operands = operands.items, .type = of_all.type, .least = least orelse return null };
    }

    /// The whole number `param` is where the file writes it out, typed or
    /// not: a signed constant of 0 or more bounds the result as well.
    fn bound(z: *Sizer, param: Node.Index) Allocator.Error!?u64 {
        if (ints.constant(z.t, param, 0)) |value| return value;
        return switch (try capped.constant(z, param, true, 0)) {
            .value => |value| value,
            .none, .other, .at_least => null,
        };
    }

    /// Whether `param`, no constant the file writes out, is known when the
    /// code is compiled all the same: a `comptime` parameter, or a constant
    /// of a container. Its value may be what bounds the call.
    fn isFixed(t: Types, param: Node.Index) bool {
        const n = ints.unparen(t.tree, param);
        if (t.tree.nodeTag(n) != .identifier) return false;
        return capped.comptimeKnown(t, n) or (!t.isLocal(n) and t.constDecl(n) != null);
    }
};

/// An integer the file shows to be signed, and its type, when that is shown
/// too: null for a sum with something that may be wider.
const Signed = struct {
    type: ?Node.Index,

    /// What arithmetic on two of them makes.
    fn with(a: Signed, tree: *const Ast, b: Signed) Signed {
        const x = a.type orelse return a;
        const y = b.type orelse return b;
        return .{ .type = if (ints.noWider(tree, y, x)) x else if (ints.noWider(tree, x, y)) y else null };
    }
};

/// `node` as a signed integer: declared one, by its own name or by one the
/// file gives it (`const Cell = i32;`), or made by arithmetic with one,
/// which Zig refuses with a float or with an unsigned integer as wide.
fn signed(t: Types, node: Node.Index, depth: u8) ?Signed {
    const tree = t.tree;
    if (depth > 6) return null;
    const n = ints.unparen(tree, node);
    if (ints.declaredType(t, n, 0)) |declared| {
        const meant = if (tree.nodeTag(declared) == .identifier) t.constInit(declared) orelse declared else declared;
        return if (ints.isSignedInt(tree, meant)) .{ .type = declared } else null;
    }
    switch (tree.nodeTag(n)) {
        .identifier => return signed(t, t.localInit(n) orelse return null, depth + 1),
        .negation => return signed(t, tree.nodeData(n).node, depth + 1),
        .add, .sub, .mul, .add_wrap, .sub_wrap, .mul_wrap, .add_sat, .sub_sat, .mul_sat => {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            return signedPair(t, lhs, rhs, depth);
        },
        .builtin_call_two, .builtin_call_two_comma => {
            for ([_][]const u8{ "@min", "@divTrunc", "@divFloor", "@rem", "@mod" }) |name| {
                if (!syntax.isBuiltin(tree, n, name)) continue;
                var buffer: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, n).?;
                return if (params.len == 2) signedPair(t, params[0], params[1], depth) else null;
            }
            return null;
        },
        else => return null,
    }
}

/// What `a` and `b` make together, when one of them is signed.
fn signedPair(t: Types, a: Node.Index, b: Node.Index, depth: u8) ?Signed {
    if (ints.constant(t, a, 0) != null) return signed(t, b, depth + 1);
    if (ints.constant(t, b, 0) != null) return signed(t, a, depth + 1);
    const x = signed(t, a, depth + 1);
    const y = signed(t, b, depth + 1);
    if (x == null and y == null) return null;
    return (x orelse return .{ .type = null }).with(t.tree, y orelse return .{ .type = null });
}

/// Where a constant taken from the call's result leaves less than zero.
const Past = struct {
    node: Node.Index,
    /// The least the call can return for which it does not.
    enough: u64,
};

/// Where the arithmetic around `start`, the call or a use of `local`, which
/// has its type, first goes below zero when the call returns the least it
/// can there.
fn below(tests: *Tests, floor: Floor, start: Node.Index, local: ?Ast.full.VarDecl) Allocator.Error!?Past {
    if (try taken(tests.z, start, floor.least) == null) return null;
    return taken(tests.z, start, try tests.least(floor, start, local) orelse return null);
}

/// Where the arithmetic around `start` first goes below zero when `start`
/// is `least`, through parentheses, `+` and `*` by a constant, and a `-`
/// that leaves enough. Null when it does not, or meets anything else.
fn taken(z: *Sizer, start: Node.Index, least: u64) Allocator.Error!?Past {
    const t = z.t;
    const tree = t.tree;
    // What is made of the result: `scale` times it, and `plus`.
    var scale: i128 = 1;
    var plus: i128 = 0;
    var child = start;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
        const tag = tree.nodeTag(parent);
        switch (tag) {
            .grouped_expression => continue,
            .add, .sub, .mul, .assign_add, .assign_sub, .assign_mul => {},
            else => return null,
        }
        const lhs, const rhs = tree.nodeData(parent).node_and_node;
        const k = switch (try capped.constant(z, if (lhs == child) rhs else lhs, false, 0)) {
            .value => |value| value,
            .none, .other, .at_least => return null,
        };
        switch (tag) {
            .add, .assign_add => plus +|= k,
            .mul, .assign_mul => {
                if (k == 0) return null;
                scale *|= k;
                plus *|= k;
            },
            // `16 - @max(x, 1)` takes the result from the constant.
            else => {
                if (lhs != child) return null;
                plus -|= k;
                if (scale *| least +| plus >= 0) continue;
                return .{ .node = parent, .enough = std.math.lossyCast(u64, @divFloor(-plus -| 1, scale) + 1) };
            },
        }
    }
    return null;
}

/// What each function of the file compares, gathered at the first question.
const Tests = struct {
    z: *Sizer,
    /// By the function they are in, in source order.
    all: ?std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Node.Index)) = null,

    /// The comparisons before a use that are looked at. After more of them,
    /// the use is taken to be held high enough.
    const most = 64;
    /// The nodes of a comparison, and of an operand, that are. One of more
    /// is taken to speak of the other.
    const longest = 16;

    /// The least the call of `floor` can have returned where `use` runs, by
    /// the comparisons before it that hold there, of `local`, which is the
    /// call's result, or of what the call was given. Null when one may hold
    /// it higher by what the file does not show: a comparison with no
    /// constant (`if (len > n)`), or of arithmetic on it.
    fn least(all: *Tests, floor: Floor, use: Node.Index, local: ?Ast.full.VarDecl) Allocator.Error!?u64 {
        const t = all.z.t;
        const tree = t.tree;
        if (all.all == null) all.all = try gather(all.z.arena, t);
        var least_here = floor.least;
        const comparisons = all.all.?.get(t.enclosingFn(use) orelse return null) orelse return least_here;
        for (comparisons.items, 0..) |comparison, asked| {
            if (tree.nodeMainToken(comparison) >= tree.nodeMainToken(use)) break;
            if (asked == most) return null;
            const when = for ([_]bool{ true, false }) |when| {
                if (paths.holdsAt(t, comparison, when, use)) break when;
            } else continue;
            least_here = try all.raised(floor, local, comparison, when, least_here) orelse return null;
        }
        return least_here;
    }

    /// `from`, or what `comparison`, which is `when`, says the least is.
    fn raised(all: *Tests, floor: Floor, local: ?Ast.full.VarDecl, comparison: Node.Index, when: bool, from: u64) Allocator.Error!?u64 {
        const t = all.z.t;
        const tree = t.tree;
        const written = syntax.Rel.of(tree.nodeTag(comparison)).?;
        const rel = if (when) written else written.negate();
        const lhs, const rhs = tree.nodeData(comparison).node_and_node;
        const is_left = isPlace(t, floor, local, lhs);
        if (!is_left and !isPlace(t, floor, local, rhs)) return if (speaksOf(t, floor, local, comparison)) null else from;
        const against = try capped.constant(all.z, if (is_left) rhs else lhs, true, 0);
        return atLeast(if (is_left) rel else rel.flip(), against, from);
    }

    /// The least of a number that is `from` or more and `rel` to `against`.
    fn atLeast(rel: syntax.Rel, against: capped.Constant, from: u64) ?u64 {
        const value = switch (against) {
            .value => |value| value,
            .none, .other, .at_least => return switch (rel) {
                .lt, .le, .ne => from,
                .gt, .ge, .eq => null,
            },
        };
        return switch (rel) {
            .lt, .le => from,
            .gt => @max(from, value +| 1),
            .ge, .eq => @max(from, value),
            .ne => if (value == from) from +| 1 else from,
        };
    }

    /// Whether `node` is the local, or written as what the call was given.
    fn isPlace(t: Types, floor: Floor, local: ?Ast.full.VarDecl, node: Node.Index) bool {
        const n = ints.unparen(t.tree, node);
        if (local) |decl| if (isUse(t, n, decl)) return true;
        for (floor.operands) |operand| if (syntax.sameTokens(t.tree, n, ints.unparen(t.tree, operand))) return true;
        return false;
    }

    /// Whether `comparison` says something of either that is not solved:
    /// it is of arithmetic on one (`len - 16 >= 0`), or of a part of what
    /// the call was given (`end > start`, for `@max(end - start, 0)`).
    fn speaksOf(t: Types, floor: Floor, local: ?Ast.full.VarDecl, comparison: Node.Index) bool {
        var nodes = t.within(comparison, .everything);
        var asked: usize = 0;
        while (nodes.next()) |node| : (asked += 1) {
            if (asked == longest) return true;
            if (!isWhole(t, node)) continue;
            if (isPlace(t, floor, local, node)) return true;
            for (floor.operands) |operand| if (isPart(t, operand, node)) return true;
        }
        return false;
    }

    /// Whether `place` is one of the places `operand` is arithmetic on.
    fn isPart(t: Types, operand: Node.Index, place: Node.Index) bool {
        var nodes = t.within(operand, .everything);
        var asked: usize = 0;
        while (nodes.next()) |node| : (asked += 1) {
            if (asked == longest) return true;
            if (isWhole(t, node) and syntax.sameTokens(t.tree, node, place)) return true;
        }
        return false;
    }

    /// Whether `node` is a place, and no part of a longer one: `self.len`,
    /// and not the `self` of it.
    fn isWhole(t: Types, node: Node.Index) bool {
        if (!syntax.isPlace(t.tree, node)) return false;
        const around = t.parents[@backingInt(node)].unwrap() orelse return true;
        return t.tree.nodeTag(around) != .field_access;
    }

    fn gather(arena: Allocator, t: Types) Allocator.Error!std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Node.Index)) {
        var all: std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Node.Index)) = .empty;
        for (t.tree.nodes.items(.tag), 0..) |tag, i| {
            if (syntax.Rel.of(tag) == null) continue;
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const of = try all.getOrPutValue(arena, t.enclosingFn(node) orelse continue, .empty);
            try of.value_ptr.append(arena, node);
        }
        return all;
    }
};

/// The finding for `past`, on the call of `floor` or on `local`, the one
/// that takes its type.
fn found(arena: Allocator, tree: *const Ast, floor: Floor, past: Past, local: ?Ast.full.VarDecl) Allocator.Error!Finding {
    return .{
        .offset = tree.tokenStart(tree.firstToken(past.node)),
        .hint = try hint(arena, tree, floor, local),
        .detail = .{ .capped = .{ .max = .{
            .expression = tree.getNodeSource(past.node),
            .call = tree.getNodeSource(floor.call),
            .local = if (local) |decl| tree.tokenSlice(decl.ast.mut_token + 1) else null,
            .enough = past.enough,
        } } },
    };
}

/// The fix, written out: `@as(i64, @max(len, 1))`, or the declaration of
/// the local with its type written.
fn hint(arena: Allocator, tree: *const Ast, floor: Floor, local: ?Ast.full.VarDecl) Allocator.Error![]const u8 {
    const call = tree.getNodeSource(floor.call);
    const type_name = if (floor.type) |type_expr| tree.getNodeSource(type_expr) else "T";
    const which = if (floor.type == null) try arena.print(" with `T` the signed type of `{s}`", .{tree.getNodeSource(floor.operands[0])}) else "";
    if (local) |decl| {
        return arena.print("write the local's type, which keeps the call's result signed: `{s} {s}: {s} = {s};`{s}", .{ tree.tokenSlice(decl.ast.mut_token), tree.tokenSlice(decl.ast.mut_token + 1), type_name, call, which });
    }
    return arena.print("keep it signed before the arithmetic, `@as({s}, {s})`{s}, or give it a local declared so", .{ type_name, call, which });
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col expression (under n)`, in source order.
fn expectFloored(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var findings: std.ArrayList(Finding) = .empty;
    var sizer: Sizer = .{ .arena = arena, .t = try .init(arena, &tree) };
    try check(&sizer, &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const f = finding.detail.capped.max;
        try out.writer.print("{d}:{d} {s} (under {d})\n", .{ loc.line + 1, loc.column + 1, f.expression, f.enough });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a constant taken from @max of a signed integer and a lower bound (#574)" {
    try expectFloored(
        \\fn room(len: i64) i64 { return @max(len, 1) - 16; }
        \\fn swapped(len: i32) i32 { return @max(0, len) - 1; }
        \\fn size(len: isize) isize { return (@max(len, 1)) - 2; }
        \\const margin = 4;
        \\fn named(cols: i32) i32 { return @max(cols, 1) - margin; }
        \\const least: i32 = 1;
        \\fn typedBound(cols: i32) i32 { return @max(cols, least) - 2; }
        \\fn field(s: *const S) i32 { return @max(s.cols, 0) - 2; }
        \\const S = struct { cols: i32 };
        \\fn sum(a: i64, b: i64) i64 { return @max(a - b, 0) - 1; }
        \\fn call(a: i64) i64 { return @max(a - f(), 0) - 1; }
        \\fn clamped(x: i32) i32 { return @max(@min(x, 10), 0) - 5; }
        \\const Cell = i32;
        \\fn aliased(x: Cell) Cell { return @max(x, 0) - 5; }
        \\fn two(a: i32, b: i64) i64 { return @max(a, b, 2) - 5; }
        \\fn local(a: i64) i64 { const d = -a; return @max(d, 0) - 5; }
        \\fn wide(w: u32) i64 { return @max(@as(i64, w) - 80, 0) - 5; }
    ,
        \\1:32 @max(len, 1) - 16 (under 16)
        \\2:35 @max(0, len) - 1 (under 1)
        \\3:36 (@max(len, 1)) - 2 (under 2)
        \\5:34 @max(cols, 1) - margin (under 4)
        \\7:39 @max(cols, least) - 2 (under 2)
        \\8:36 @max(s.cols, 0) - 2 (under 2)
        \\10:37 @max(a - b, 0) - 1 (under 1)
        \\11:30 @max(a - f(), 0) - 1 (under 1)
        \\12:33 @max(@min(x, 10), 0) - 5 (under 5)
        \\14:35 @max(x, 0) - 5 (under 5)
        \\15:37 @max(a, b, 2) - 5 (under 5)
        \\16:45 @max(d, 0) - 5 (under 5)
        \\17:30 @max(@as(i64, w) - 80, 0) - 5 (under 5)
        \\
    );
}

test "through more arithmetic by constants, at the first step below zero (#574)" {
    try expectFloored(
        \\fn added(n: i64) i64 { return @max(n, 1) + 3 - 16; }
        \\fn doubled(n: i64) i64 { return 2 * @max(n, 1) - 15; }
        \\fn stepped(n: i64) i64 { return @max(n, 1) - 1 - 1; }
        \\fn both(n: i64) i64 { return (@max(n, 1) + 1) * 2 - 5; }
        \\fn after(n: i64) i64 { return @max(n, 1) - 16 + 20; }
        \\fn enough(n: i64) i64 { return 2 * @max(n, 1) - 2; }
        \\fn room(n: i64) i64 { return @max(n, 1) + 15 - 16; }
        \\fn nothing(n: i64) i64 { return @max(n, 1) * 0 - 1; }
    ,
        \\1:31 @max(n, 1) + 3 - 16 (under 13)
        \\2:33 2 * @max(n, 1) - 15 (under 8)
        \\3:33 @max(n, 1) - 1 - 1 (under 2)
        \\4:30 (@max(n, 1) + 1) * 2 - 5 (under 2)
        \\5:31 @max(n, 1) - 16 (under 16)
        \\
    );
}

test "not below zero, or not unsigned: the bound, its sign, the types written (#574)" {
    try expectFloored(
        \\fn bound(len: i64) i64 { return @max(len, 16) - 16; }
        \\fn one(page: i64) i64 { return @max(page, 1) - 1; }
        \\fn written(len: i64) i64 { return @as(i64, @max(len, 1)) - 16; }
        \\fn negative(len: i64) i64 { return @max(len, -1) - 16; }
        \\fn unbounded(a: i64, b: i64) i64 { return @max(a, b) - 16; }
        \\fn unsigned(len: u64) u64 { return @max(len, 1) - 16; }
        \\fn mixed(a: i64, b: u32) i64 { return @max(a, b, 0) - 16; }
        \\fn float(x: f32) f32 { return @max(x, 0) - 16; }
        \\fn floatBound(x: f32) f32 { return @max(x, 0.5) - 16; }
        \\fn sum(x: f32, y: f32) f32 { return @max(x - y, 0) - 16; }
        \\fn unknown(x: anytype) @TypeOf(x) { return @max(x, 0) - 16; }
        \\fn called() i64 { return @max(f(), 0) - 16; }
        \\const margin: i64 = 16;
        \\fn typed(len: i64) i64 { return @max(len, 1) - margin; }
        \\fn runtime(len: i64, n: i64) i64 { return @max(len, 1) - n; }
        \\fn wrapping(len: i64) i64 { return @max(len, 1) -% 16; }
        \\fn saturating(len: i64) i64 { return @max(len, 1) -| 16; }
        \\fn from(len: i64) i64 { return 16 - @max(len, 1); }
        \\fn other(len: i64) i64 { return @min(len, 1) - 16; }
        \\fn size(len: i64) i64 { return @max(len, 1) - @sizeOf(usize); }
        \\const low: i64 = other.low;
        \\fn container(len: i64) i64 { return @max(len, low, 1) - 16; }
        \\fn fixed(comptime len: i64) i64 { return @max(len, 1) - 16; }
        \\fn inComptime(len: i64) i64 { return comptime @max(len, 1) - 16; }
        \\fn typeOf(len: i64) type { return @TypeOf(@max(len, 1) - 16); }
    , "");
}

test "on a local set to the call with no type written, which has its type (#574)" {
    try expectFloored(
        \\fn room(len: i64) i64 { const m = @max(len, 1); return m - 16; }
        \\fn grouped(len: i64) i64 { const m = (@max(len, 1)); return (m + 2) - 16; }
        \\fn taken(len: i64) i64 { var m = @max(len, 1); m -= 16; return m; }
        \\fn own(len: i64) i64 { var m = @max(len, 1); m = m - 16; return m; }
        \\fn down(n: i32) void { var i = @max(n, 0); while (i >= 0) : (i -= 1) f(i); }
        \\fn typed(len: i64) i64 { const m: i64 = @max(len, 1); return m - 16; }
        \\fn kept(len: i64) i64 { const m = @max(len, 1); return @as(i64, m) - 16; }
        \\fn enough(len: i64) i64 { const m = @max(len, 16); return m - 16; }
        \\fn another(len: i64) i64 { { const m = @max(len, 1); f(m); } const m = len; return m - 16; }
        \\fn aligned(len: i64) i64 { const m align(@max(len, 1)) = len; return m - 16; }
        \\fn typeOf(len: i64) type { const m = @max(len, 1); return @TypeOf(m - 16); }
        \\fn atComptime() void { comptime var m = @max(@as(i64, low), 1); m -= 16; }
        \\fn before(len: i64) i64 { { const m = len; f(m - 16); } const m = @max(len, 1); return m; }
    ,
        \\1:56 m - 16 (under 16)
        \\2:61 (m + 2) - 16 (under 14)
        \\3:48 m -= 16 (under 16)
        \\4:50 m - 16 (under 16)
        \\5:62 i -= 1 (under 1)
        \\
    );
}

test "not on a var once something is stored to it, or its address is taken (#574)" {
    try expectFloored(
        \\fn set(n: i64) i64 { var m = @max(n, 1); m = 20; return m - 16; }
        \\fn raised(n: i64) i64 { var m = @max(n, 1); m += 15; return m - 16; }
        \\fn pointer(n: i64) i64 { var m = @max(n, 1); f(&m); return m - 16; }
        \\fn turns(n: i64) void { var m = @max(n, 1); while (true) : (m -= 16) { m = 20; } }
    , "");
}

test "not where a comparison holds it high enough, or may (#574)" {
    try expectFloored(
        \\fn inBranch(len: i64) i64 { const m = @max(len, 1); return if (m >= 16) m - 16 else 0; }
        \\fn over(len: i64) i64 { const m = @max(len, 1); if (m > 15) return m - 16; return 0; }
        \\fn swapped(len: i64) i64 { const m = @max(len, 1); if (16 <= m) return m - 16; return 0; }
        \\fn left(len: i64) i64 { if (len < 16) return 0; return @max(len, 1) - 16; }
        \\fn asserted(len: i64) i64 { std.debug.assert(len >= 16); return @max(len, 1) - 16; }
        \\fn equal(len: i64) i64 { if (len == 20) return @max(len, 1) - 16; return 0; }
        \\fn down(n: i32) void { var i = @max(n, 0); while (i > 0) : (i -= 1) f(i); }
        \\fn not(n: i32) void { var i = @max(n, 0); while (i != 0) : (i -= 1) f(i); }
        \\fn named(len: i64, n: i64) i64 { if (len > n) return @max(len, 1) - 16; return 0; }
        \\fn arithmetic(len: i64) i64 { if (len - 16 >= 0) return @max(len, 1) - 16; return 0; }
        \\fn part(a: i64, b: i64) i64 { if (a > b) return @max(a - b, 0) - 1; return 0; }
        \\fn second(a: i64, b: i64) i64 { if (b > 5) return @max(a, b, 0) - 5; return 0; }
        \\fn minus(len: i64) i64 { if (len > -1) return @max(len, 0) - 1; return 0; }
    , "");
}

test "where a comparison leaves it low enough (#574)" {
    try expectFloored(
        \\fn some(len: i64) i64 { const m = @max(len, 1); return if (m >= 8) m - 16 else 0; }
        \\fn below(len: i64, n: i64) i64 { if (len < n) return @max(len, 1) - 16; return 0; }
        \\fn not(len: i64) i64 { if (len != 3) return @max(len, 1) - 16; return 0; }
        \\fn others(len: i64, n: i64) i64 { if (n > 16) return @max(len, 1) - 16; return 0; }
        \\fn goesOn(len: i64) i64 { if (len >= 16) f(len); return @max(len, 1) - 16; }
        \\fn later(len: i64) i64 { const r = @max(len, 1) - 16; if (len >= 16) return r; return 0; }
        \\fn least(len: i64) i64 { if (len <= 16) return @max(len, 1) - 16; return 0; }
        \\fn checked(len: i64) i64 { const r = @max(len, 1) - 16; if (len < 16) return 0; return r; }
        \\fn elsewhere(len: i64) bool { return len >= 16; }
    ,
        \\1:68 m - 16 (under 16)
        \\2:54 @max(len, 1) - 16 (under 16)
        \\3:45 @max(len, 1) - 16 (under 16)
        \\4:54 @max(len, 1) - 16 (under 16)
        \\5:57 @max(len, 1) - 16 (under 16)
        \\6:36 @max(len, 1) - 16 (under 16)
        \\7:48 @max(len, 1) - 16 (under 16)
        \\8:38 @max(len, 1) - 16 (under 16)
        \\
    );
}

test "more comparisons before it than are looked at: taken to be held (#574)" {
    const line = "if (n > 3) f(n); ";
    inline for (.{ Tests.most, Tests.most + 1 }, .{ "1:1128 @max(len, 1) - 16 (under 16)\n", "" }) |count, expected| {
        const turns: [count][line.len]u8 = @splat(line.*);
        const source = "fn room(len: i64, n: i64) i64 { " ++ @as(*const [count * line.len]u8, @ptrCast(&turns)) ++ "return @max(len, 1) - 16; }";
        try expectFloored(source, expected);
    }
}

test "the hint names the type, the widest of a sum's, or whose it is (#574)" {
    const code =
        \\fn a(len: i64) i64 { return @max(len, 1) - 16; }
        \\fn b(len: i32) i32 { var m = @max(len, 1); m -= 16; return m; }
        \\fn c(x: i32, y: i64) i64 { return @max(x + y, 1) - 16; }
        \\fn d(x: i32) i64 { return @max(x + f(), 1) - 16; }
        \\fn e(x: i32) i64 { const m = @max(x + f(), 1); return m - 16; }
        \\fn g(x: isize, y: i64) i64 { return @max(x, y, 1) - 16; }
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree: Ast = try .parse(arena, code, .{});
    var findings: std.ArrayList(Finding) = .empty;
    var sizer: Sizer = .{ .arena = arena, .t = try .init(arena, &tree) };
    try check(&sizer, &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    const written = [_][]const u8{
        "`@as(i64, @max(len, 1))`, or",
        "`var m: i32 = @max(len, 1);`",
        "`@as(i64, @max(x + y, 1))`, or",
        "`@as(T, @max(x + f(), 1))` with `T` the signed type of `x + f()`, or",
        "`const m: T = @max(x + f(), 1);` with `T` the signed type of `x + f()`",
        "`@as(T, @max(x, y, 1))` with `T` the signed type of `x`, or",
    };
    try std.testing.expectEqual(written.len, findings.items.len);
    for (written, findings.items) |hinted, finding| {
        if (std.mem.find(u8, finding.hint, hinted) != null) continue;
        std.debug.print("no {s} in: {s}\n", .{ hinted, finding.hint });
        return error.TestExpectedEqual;
    }
}
