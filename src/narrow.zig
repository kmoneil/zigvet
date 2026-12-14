//! Rule twenty-four, narrow: a narrow unsigned integer plus or times a
//! constant as a slice's bound, an index or a call's argument, computed in
//! its own narrow type.
//!
//!     if (offset == 0 or @as(usize, offset) + 6 > sub.len) return null;
//!     if (std.mem.readInt(u16, sub[offset + 4 ..][0..2], .big) != 0x8000) return null;
//!
//! Zig computes `offset + 4` in `offset`'s type, `u16`, and widens only the
//! result to the `usize` the slice takes. The check above is widened and
//! passes for `offset` 0xFFFC to 0xFFFF in a slice of 64 KB or more; the
//! index is not, and overflows: a panic in Debug and ReleaseSafe, the
//! wrong bytes in ReleaseFast and ReleaseSmall.
//!
//! What is reported is `x + k`, `k + x`, `x * k` or `k * x`, with `k` a
//! number literal and `x` an unsigned integer narrower than 32 bits (`u8`,
//! `u16`), as declared (`ints.declaredType`) or as a read off the wire
//! makes it (`hsd.decode(u8)`, `try r.takeByte()`: `readOf`), with the
//! constants added or multiplied onto it after (`len + 2 + 1`: `chain`).
//! Anywhere in a slice's start or end or an index (`sub[x + 4 ..]`,
//! `points[start .. end + 1]`, `table[i * 2]`), or in a call's argument,
//! through the arithmetic around it but not into a call or a cast. Only in
//! a function that also treats `x` itself, the same tokens, as an offset
//! into a slice longer than its type counts: it widens it (`@as(usize,
//! x)`, or any wider unsigned type, or a local declared wider with `x` as
//! its initializer, `const end: usize = x;`), or compares it with or
//! subtracts it from a `.len` (`x > sub.len`, `sub.len - x`). And not when
//! the function compares `x` with a number literal (`if (level > 6)
//! return null;`), which bounds it. A narrow index written alone is as
//! often bounded by a loop or a table's size: over the standard library,
//! eleven application repos and fourteen public projects, 29 of them, none
//! a bug. Not `+%`, which wraps on purpose.
//!
//! A call's argument (#368) is widened where the parameter it is given to
//! is declared wider (`ensure(len + 3)` with `fn ensure(amt: usize)`), or
//! may be where the file does not declare the call (`hsd.ensure(len + 3)`).
//! There `x` is a length or an offset also where the function slices with
//! it alone (`buf[0..len]`) or passes it alone to a call that is not
//! declared narrow (`hsd.slice(len)`): `argument`. A declared parameter
//! with no such use was five reports over the same code, none reachable.
//! Not a parameter declared no wider, a call generic over `x`'s type
//! (`intRangeLessThan(u8, x + 1, n)`), or a sum the function also gives a
//! narrow parameter, where it must fit anyway.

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

/// Appends a finding for every narrow sum or product of a constant that
/// slices, indexes or is passed to a wider parameter. Everything is
/// allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var r: Rule = .{ .arena = arena, .tree = tree, .findings = findings };
    var candidates: std.ArrayList(Node.Index) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .slice_open, .slice, .slice_sentinel => {
                candidates.clearRetainingCapacity();
                const full = tree.fullSlice(node).?;
                try arithmetic(arena, tree, full.ast.start, &candidates);
                if (full.ast.end.unwrap()) |end| try arithmetic(arena, tree, end, &candidates);
                try r.consider(candidates.items, .index);
            },
            .array_access => {
                candidates.clearRetainingCapacity();
                try arithmetic(arena, tree, tree.nodeData(node).node_and_node[1], &candidates);
                try r.consider(candidates.items, .index);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node).?;
                for (call.ast.params, 0..) |arg, index| {
                    candidates.clearRetainingCapacity();
                    try arithmetic(arena, tree, arg, &candidates);
                    try r.consider(candidates.items, .{ .argument = .{ .call = node, .index = index } });
                }
            },
            else => {},
        }
    }
}

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    /// Made at the first candidate, as most files have none.
    types: ?Types = null,

    /// Where a candidate is written: a slice's bound or an index, or
    /// argument `index` of `call`.
    const Site = union(enum) {
        index,
        argument: struct { call: Node.Index, index: usize },
    };

    fn consider(r: *Rule, candidates: []const Node.Index, site: Site) Allocator.Error!void {
        const tree = r.tree;
        for (candidates) |candidate| {
            const x, const k = withConstant(tree, candidate) orelse continue;
            if (r.types == null) r.types = try .init(r.arena, tree);
            const t = r.types.?;
            const narrow = narrowType(t, x) orelse continue;
            if (narrow.bits >= 32) continue;
            const function = enclosingFn(tree, t.parents, candidate) orelse continue;
            const uses = usesOf(t, function, x, narrow.bits);
            if (uses.bounded) continue;
            const top, const constant = chain(tree, t.parents, candidate, k);
            const into: Finding.Narrow.Into, const target = switch (site) {
                .index => if (uses.offset != null) .{ .index, "usize" } else continue,
                .argument => |a| argument(t, function, a.call, a.index, top, x, narrow, uses) orelse continue,
            };
            try r.findings.append(r.arena, .{
                .offset = tree.tokenStart(tree.firstToken(top)),
                .hint = try hint(r.arena, tree, top, x, target),
                .detail = .{ .narrow = .{
                    .expression = tree.getNodeSource(top),
                    .operand = tree.getNodeSource(x),
                    .type = narrow.name,
                    .overflows_at = overflowsAt(tree.nodeTag(top), constant, narrow.bits),
                    .into = into,
                } },
            });
        }
    }
};

/// Where `sum`, passed as argument `index` of `call` with `x` its narrow
/// operand, is widened, and the type it is widened to: a parameter of a
/// function the file declares, declared wider than `x`; or an argument of
/// a call the file does not declare. Either only where the function also
/// takes `x` itself for a length or an offset, which says it ranges over
/// its whole type (`uses.offset`, `lengthUse`). Null for a parameter the
/// file declares no wider, a call generic over `x`'s type
/// (`intRangeLessThan(u8, x + 1, n)`), a sum the function also passes to a
/// parameter declared no wider, which keeps it narrow by design (`indent +
/// 4` to the function's own `indent: u8`), or nothing that says `x` is a
/// length.
fn argument(t: Types, function: Node.Index, call_node: Node.Index, index: usize, sum: Node.Index, x: Node.Index, narrow: Width, uses: Uses) ?struct { Finding.Narrow.Into, []const u8 } {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, call_node).?;
    if (takesType(tree, call, narrow.name)) return null;
    const callee = tree.getNodeSource(call.ast.fn_expr);
    var parameter: ?struct { name: []const u8, type: Node.Index } = null;
    if (parameterOf(t, call, index)) |resolved| {
        const param = resolved orelse return null;
        const type_expr = param.type_expr orelse return null;
        if (!wider(tree, type_expr, narrow.bits)) return null;
        parameter = .{ .name = if (param.name_token) |token| tree.tokenSlice(token) else "_", .type = type_expr };
    }
    if (keptNarrow(t, function, sum, narrow.bits)) return null;
    const use = tree.getNodeSource(uses.offset orelse lengthUse(t, function, x, narrow) orelse return null);
    const p = parameter orelse return .{ .{ .argument = .{ .callee = callee, .use = use } }, "usize" };
    const type_name = tree.getNodeSource(p.type);
    return .{ .{ .parameter = .{ .function = callee, .name = p.name, .type = type_name, .use = use } }, type_name };
}

/// Whether `call` is given the type `name` as an argument, as a generic
/// read or a range of `name`'s values is: `intRangeLessThan(u8, x + 1, n)`.
/// Not an allocation (a name with `alloc` or `Alloc` in it), whose type is
/// what it allocates and whose count is a `usize`: `gpa.alloc(u8, n + 1)`.
fn takesType(tree: *const Ast, call: Ast.full.Call, name: []const u8) bool {
    const callee = calleeName(tree, call) orelse "";
    if (std.mem.find(u8, callee, "alloc") != null or std.mem.find(u8, callee, "Alloc") != null) return false;
    for (call.ast.params) |arg| {
        const n = ints.unparen(tree, arg);
        if (tree.nodeTag(n) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), name)) return true;
    }
    return false;
}

/// Whether `function` passes `sum`, the same tokens, to a parameter the
/// file declares no wider than `bits`: there it must fit the narrow type
/// anyway, so widening one use of it fixes nothing.
fn keptNarrow(t: Types, function: Node.Index, sum: Node.Index, bits: u16) bool {
    const tree = t.tree;
    const first = tree.firstToken(function);
    const last = tree.lastToken(function);
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .call_one, .call_one_comma, .call, .call_comma => {},
            else => continue,
        }
        const at = tree.nodeMainToken(node);
        if (at < first or at > last) continue;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        for (call.ast.params, 0..) |arg, index| {
            if (!sameTokens(tree, ints.unparen(tree, arg), sum)) continue;
            if (widens(t, call, index, bits) == .narrow) return true;
        }
    }
    return false;
}

/// The parameter argument `index` of `call` is given to, when `call` names
/// a function the file declares (`Types.callee`), a method's receiver
/// counted; null within when it has no such parameter, and null for a
/// call the file does not declare.
fn parameterOf(t: Types, call: Ast.full.Call, index: usize) ??Ast.full.FnProto.Param {
    const tree = t.tree;
    const fn_decl, const offset = t.callee(call.ast.fn_expr) orelse return null;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    var params = proto.iterate(tree);
    var i: usize = 0;
    while (params.next()) |param| : (i += 1) {
        if (i == index + offset) return param;
    }
    return @as(?Ast.full.FnProto.Param, null);
}

/// Where `function` uses `x`, the same tokens, alone as a length or an
/// offset: a slice's start or end (`buf[0..len]`), or an argument of a
/// call, to a parameter declared wider, or to a call the file does not
/// declare (`hsd.slice(len)`) and that is not generic over `x`'s type.
fn lengthUse(t: Types, function: Node.Index, x: Node.Index, narrow: Width) ?Node.Index {
    const tree = t.tree;
    const first = tree.firstToken(function);
    const last = tree.lastToken(function);
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const at = tree.nodeMainToken(node);
        if (at < first or at > last) continue;
        if (lengthAt(t, node, x, narrow)) return node;
    }
    return null;
}

/// Whether `node` takes `x`, the same tokens, alone for a length or an
/// offset, as `lengthUse` says.
fn lengthAt(t: Types, node: Node.Index, x: Node.Index, narrow: Width) bool {
    const tree = t.tree;
    switch (tree.nodeTag(node)) {
        .slice_open, .slice, .slice_sentinel => {
            const full = tree.fullSlice(node).?;
            if (sameTokens(tree, ints.unparen(tree, full.ast.start), x)) return true;
            const end = full.ast.end.unwrap() orelse return false;
            return sameTokens(tree, ints.unparen(tree, end), x);
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node).?;
            if (takesType(tree, call, narrow.name)) return false;
            for (call.ast.params, 0..) |arg, index| {
                if (!sameTokens(tree, ints.unparen(tree, arg), x)) continue;
                if (widens(t, call, index, narrow.bits) != .narrow) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// What the parameter argument `index` of `call` is given to does with a
/// value `bits` wide: `unknown` for a call the file does not declare,
/// `wider` for a parameter declared wider, and `narrow` for one declared no
/// wider, an `anytype` and an argument past the last parameter.
fn widens(t: Types, call: Ast.full.Call, index: usize, bits: u16) enum { unknown, wider, narrow } {
    const resolved = parameterOf(t, call, index) orelse return .unknown;
    const param = resolved orelse return .narrow;
    return if (wider(t.tree, param.type_expr orelse return .narrow, bits)) .wider else .narrow;
}

/// A narrow unsigned type: its bits, and its name as written.
const Width = struct { bits: u16, name: []const u8 };

/// The unsigned type `x` is declared with (`ints.declaredType`), or, for a
/// local with no type written, the one the read that makes it gives
/// (`readOf`). Null for anything else, or a type that is not an unsigned
/// integer of a fixed width.
fn narrowType(t: Types, x: Node.Index) ?Width {
    const tree = t.tree;
    if (ints.declaredType(t, x, 0)) |declared| {
        return .{ .bits = ints.unsignedBits(tree, declared) orelse return null, .name = tree.getNodeSource(declared) };
    }
    if (tree.nodeTag(x) != .identifier) return null;
    return readOf(tree, t.localInit(x) orelse return null);
}

/// What a read of an integer off the wire gives, through a `try`: `T` of
/// `decode(u8)`, `takeInt(u16, .big)`, `peekInt`, `readInt`, `takeVarInt`
/// and `readVarInt` (a TLS decoder's and `std.Io.Reader`'s), and `u8` of
/// `takeByte()`, `peekByte()` and `readByte()`.
fn readOf(tree: *const Ast, value: Node.Index) ?Width {
    var n = ints.unparen(tree, value);
    if (tree.nodeTag(n) == .@"try") n = ints.unparen(tree, tree.nodeData(n).node);
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, n) orelse return null;
    const name = calleeName(tree, call) orelse return null;
    const bytes = [_][]const u8{ "takeByte", "peekByte", "readByte" };
    for (bytes) |byte| if (std.mem.eql(u8, name, byte) and call.ast.params.len == 0) return .{ .bits = 8, .name = "u8" };
    const typed = [_][]const u8{ "decode", "takeInt", "peekInt", "readInt", "takeVarInt", "readVarInt" };
    for (typed) |read| {
        if (!std.mem.eql(u8, name, read) or call.ast.params.len == 0) continue;
        const type_expr = call.ast.params[0];
        return .{ .bits = ints.unsignedBits(tree, type_expr) orelse return null, .name = tree.getNodeSource(type_expr) };
    }
    return null;
}

/// The name of the function `call` calls: `ensure` of `hsd.ensure(n)`.
fn calleeName(tree: *const Ast, call: Ast.full.Call) ?[]const u8 {
    const callee = call.ast.fn_expr;
    return switch (tree.nodeTag(callee)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
        .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
        else => null,
    };
}

/// The outermost arithmetic of `node`'s operator around it whose other
/// operands are number literals (`len + 2 + 1` for `len + 2`, through
/// parentheses), and its constants added or multiplied together: what is
/// computed in the narrow type before anything widens it. Null for the
/// constant when one of them does not read as a number.
fn chain(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index, k: Node.Index) struct { Node.Index, ?u64 } {
    const op = tree.nodeTag(node);
    var constant = literal(tree, k);
    var top = node;
    var child = node;
    while (parents[@backingInt(child)].unwrap()) |parent| {
        child = parent;
        if (tree.nodeTag(parent) == .grouped_expression) continue;
        if (tree.nodeTag(parent) != op) break;
        const lhs, const rhs = tree.nodeData(parent).node_and_node;
        const other = ints.unparen(tree, if (ints.unparen(tree, lhs) == top) rhs else lhs);
        if (tree.nodeTag(other) != .number_literal) break;
        const more = literal(tree, other);
        constant = if (constant != null and more != null) switch (op) {
            .add => std.math.add(u64, constant.?, more.?) catch null,
            else => std.math.mul(u64, constant.?, more.?) catch null,
        } else null;
        top = parent;
    }
    return .{ top, constant };
}

fn literal(tree: *const Ast, node: Node.Index) ?u64 {
    return std.fmt.parseInt(u64, tree.tokenSlice(tree.nodeMainToken(node)), 0) catch null;
}

/// The fix, written out: `@as(usize, offset) + 4` for `offset + 4`, with
/// `target` the type it is widened to.
fn hint(arena: Allocator, tree: *const Ast, top: Node.Index, x: Node.Index, target: []const u8) Allocator.Error![]const u8 {
    const source = tree.getNodeSource(top);
    const name = tree.getNodeSource(x);
    const from = tree.tokenStart(tree.firstToken(x)) - tree.tokenStart(tree.firstToken(top));
    const fixed = try arena.print("{s}@as({s}, {s}){s}", .{ source[0..from], target, name, source[from + name.len ..] });
    return arena.print("widen it before the arithmetic, `{s}`, or declare `{s}` a `{s}`", .{ fixed, name, target });
}

/// Appends `node` and every operand under it, through `+`, `-`, `*` and
/// parentheses, that is itself a plain `+` or `*`: what is computed in the
/// operands' own type before the index takes it. Not into a call or a
/// cast, whose result has a type of its own.
fn arithmetic(arena: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    switch (tree.nodeTag(node)) {
        .grouped_expression => try arithmetic(arena, tree, tree.nodeData(node).node_and_token[0], out),
        .add, .mul => {
            try out.append(arena, node);
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            try arithmetic(arena, tree, lhs, out);
            try arithmetic(arena, tree, rhs, out);
        },
        .sub => {
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            try arithmetic(arena, tree, lhs, out);
            try arithmetic(arena, tree, rhs, out);
        },
        else => {},
    }
}

/// `x` and `k` of `x + k`, `k + x`, `x * k` or `k * x`, with `k` a number
/// literal and `x` anything else.
fn withConstant(tree: *const Ast, node: Node.Index) ?struct { Node.Index, Node.Index } {
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    const l = ints.unparen(tree, lhs);
    const r = ints.unparen(tree, rhs);
    const l_literal = tree.nodeTag(l) == .number_literal;
    const r_literal = tree.nodeTag(r) == .number_literal;
    if (l_literal == r_literal) return null;
    return if (r_literal) .{ l, r } else .{ r, l };
}

/// The first value of the operand at which `x + constant` or
/// `x * constant` (`op`) in a type of `bits` bits overflows.
fn overflowsAt(op: Ast.Node.Tag, constant: ?u64, bits: u16) ?u64 {
    const c = constant orelse return null;
    const max = (@as(u64, 1) << @intCast(bits)) - 1;
    if (c == 0 or c > max) return null;
    return switch (op) {
        .add => max - c + 1,
        .mul => max / c + 1,
        else => null,
    };
}

/// What `function` says of `x`, the same tokens.
const Uses = struct {
    /// Where it treats `x` as an offset into a slice longer than its type
    /// counts: it widens it (`said`), or compares it with or subtracts it
    /// from a `.len`.
    offset: ?Node.Index = null,
    /// Whether it compares `x` with a number literal (`x > 6`), which
    /// bounds it.
    bounded: bool = false,
};

fn usesOf(t: Types, function: Node.Index, x: Node.Index, bits: u16) Uses {
    const tree = t.tree;
    const first = tree.firstToken(function);
    const last = tree.lastToken(function);
    var uses: Uses = .{};
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const at = tree.nodeMainToken(node);
        if (at < first or at > last) continue;
        switch (said(tree, node, x, bits)) {
            .nothing => {},
            .offset => if (uses.offset == null) {
                uses.offset = node;
            },
            .bounded => uses.bounded = true,
        }
    }
    return uses;
}

/// What `node` says of `x`: that it is an offset into a slice, `@as(usize,
/// x)` (any wider unsigned type), a local declared wider with `x` as its
/// initializer, `x > sub.len` or `sub.len - x`; or that it is bounded by a
/// constant, `x > 6`, which keeps a small sum from overflowing.
fn said(tree: *const Ast, node: Node.Index, x: Node.Index, bits: u16) enum { nothing, offset, bounded } {
    const to, const value = switch (tree.nodeTag(node)) {
        .less_than, .greater_than, .less_or_equal, .greater_or_equal, .sub => {
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            const l = ints.unparen(tree, lhs);
            const r = ints.unparen(tree, rhs);
            if (tree.nodeTag(node) != .sub and (literalAgainst(tree, l, r, x) or literalAgainst(tree, r, l, x))) return .bounded;
            return if (againstLen(tree, l, r, x) or againstLen(tree, r, l, x)) .offset else .nothing;
        },
        .builtin_call_two, .builtin_call_two_comma => as: {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@as")) return .nothing;
            var buffer: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, node).?;
            if (params.len != 2) return .nothing;
            break :as .{ params[0], params[1] };
        },
        .simple_var_decl, .local_var_decl, .aligned_var_decl => decl: {
            const decl = tree.fullVarDecl(node).?;
            break :decl .{ decl.ast.type_node.unwrap() orelse return .nothing, decl.ast.init_node.unwrap() orelse return .nothing };
        },
        else => return .nothing,
    };
    if (!wider(tree, to, bits)) return .nothing;
    return if (sameTokens(tree, ints.unparen(tree, value), x)) .offset else .nothing;
}

/// Whether `side` is `x`, the same tokens, and `other` a number literal.
fn literalAgainst(tree: *const Ast, side: Node.Index, other: Node.Index, x: Node.Index) bool {
    return tree.nodeTag(other) == .number_literal and sameTokens(tree, side, x);
}

/// Whether `side` is `x`, the same tokens, and `other` a `.len`, or
/// arithmetic on one (`sub.len - 4`).
fn againstLen(tree: *const Ast, side: Node.Index, other: Node.Index, x: Node.Index) bool {
    if (!sameTokens(tree, side, x)) return false;
    var n = ints.unparen(tree, other);
    while (true) switch (tree.nodeTag(n)) {
        .add, .sub, .mul, .div => n = ints.unparen(tree, tree.nodeData(n).node_and_node[0]),
        .field_access => return std.mem.eql(u8, tree.tokenSlice(tree.nodeData(n).node_and_token[1]), "len"),
        else => return false,
    };
}

/// Whether `type_expr` is `usize` or an unsigned type of more than `bits`
/// bits.
fn wider(tree: *const Ast, type_expr: Node.Index, bits: u16) bool {
    if (ints.unsignedBits(tree, type_expr)) |b| return b > bits;
    const n = ints.unparen(tree, type_expr);
    return tree.nodeTag(n) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "usize");
}

/// Whether `a` and `b` are the same tokens.
fn sameTokens(tree: *const Ast, a: Node.Index, b: Node.Index) bool {
    const a_first = tree.firstToken(a);
    const b_first = tree.firstToken(b);
    const len = tree.lastToken(a) - a_first;
    if (tree.lastToken(b) - b_first != len) return false;
    for (0..len + 1) |k| {
        const x: Ast.TokenIndex = @intCast(a_first + k);
        const y: Ast.TokenIndex = @intCast(b_first + k);
        if (tree.tokenTag(x) != tree.tokenTag(y)) return false;
        if (!std.mem.eql(u8, tree.tokenSlice(x), tree.tokenSlice(y))) return false;
    }
    return true;
}

fn enclosingFn(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index) ?Node.Index {
    var up = parents[@backingInt(node)].unwrap();
    while (up) |parent| : (up = parents[@backingInt(parent)].unwrap()) {
        if (tree.nodeTag(parent) == .fn_decl) return parent;
    }
    return null;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col expression (operand type, overflows at n)`, in source order.
fn expectNarrows(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), &tree, &findings);
    std.mem.sort(Finding, findings.items, {}, struct {
        fn before(_: void, a: Finding, b: Finding) bool {
            return a.offset < b.offset;
        }
    }.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const n = finding.detail.narrow;
        try out.writer.print("{d}:{d} {s} ({s} {s}, overflows at {?d})\n", .{ loc.line + 1, loc.column + 1, n.expression, n.operand, n.type, n.overflows_at });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a narrow sum or product as a bound or an index, widened elsewhere (#197)" {
    try expectNarrows(
        \\pub fn tagged(sub: []const u8, offset: u16) ?u32 {
        \\    if (offset == 0 or @as(usize, offset) + 6 > sub.len) return null;
        \\    if (std.mem.readInt(u16, sub[offset + 4 ..][0..2], .big) != 0x8000) return null;
        \\    return std.mem.readInt(u32, sub[offset..][0..4], .big);
        \\}
        \\pub fn contours(points: []const u8, ends: []const u16, out: []usize) void {
        \\    var start: usize = 0;
        \\    for (ends, 0..) |end, i| {
        \\        out[i] = points[start .. end + 1].len;
        \\        start = @as(usize, end) + 1;
        \\    }
        \\}
        \\fn product(t: []const u8, i: u8) u8 { const w: u32 = i; return t[w + i * 2]; }
        \\fn read(b: []const u8) u8 { const n = std.mem.readInt(u16, b[0..2], .little); _ = @as(u64, n); return b[2 + n]; }
        \\fn at(sub: []const u8, off: u16) ?u16 {
        \\    if (off > sub.len or sub.len - off < 4) return null;
        \\    return std.mem.readInt(u16, sub[off + 2 ..][0..2], .big);
        \\}
    ,
        \\3:34 offset + 4 (offset u16, overflows at 65532)
        \\9:34 end + 1 (end u16, overflows at 65535)
        \\13:70 i * 2 (i u8, overflows at 128)
        \\14:105 2 + n (n u16, overflows at 65534)
        \\17:37 off + 2 (off u16, overflows at 65534)
        \\
    );
}

test "not a narrow sum: widened, wide, wrapping, never widened, or not an index" {
    try expectNarrows(
        \\fn wide(sub: []const u8, offset: u16) u8 { return sub[@as(usize, offset) + 4]; }
        \\fn usizes(sub: []const u8, offset: usize) u8 { _ = @as(usize, offset); return sub[offset + 4]; }
        \\fn words(sub: []const u8, offset: u32) u8 { _ = @as(u64, offset); return sub[offset + 4]; }
        \\fn wrapping(sub: []const u8, i: u8) u8 { _ = @as(usize, i); return sub[i +% 1]; }
        \\fn alone(sub: []const u8, i: u8) u8 { return sub[i + 1]; }
        \\fn other(sub: []const u8, i: u8, j: u8) u8 { _ = @as(usize, j); return sub[i + 1]; }
        \\fn notIndex(i: u16) u16 { _ = @as(usize, i); return i + 1; }
        \\fn signed(sub: []const u8, i: i16) u8 { _ = @as(isize, i); return sub[@intCast(i + 1)]; }
        \\fn narrower(sub: []const u8, i: u16) u8 { _ = @as(u8, @truncate(i)); return sub[i + 1]; }
        \\fn called(sub: []const u8, i: u16) u8 { _ = @as(usize, i); return sub[f(i + 1)]; }
        \\fn f(n: u16) usize { return n; }
        \\fn bounded(t: []const u8, level: u8) u8 { if (level < t.len and level > 6) return 0; return t[level + 1]; }
        \\fn literalFirst(t: []const u8, level: u8) u8 { if (6 < level or level >= t.len) return 0; return t[level + 1]; }
        \\fn lenOfOther(t: []const u8, i: u8, j: u8) u8 { if (j > t.len) return 0; return t[i + 1]; }
        \\fn sameWidth(t: []const u8, i: u16) u8 { _ = @as(u16, i); return t[i + 1]; }
    , "");
}

test "a narrow sum passed to a wider parameter or a call, where the operand is a length (#368)" {
    try expectNarrows(
        \\fn ensure(amt: usize) error{Short}!void { if (amt > 64) return error.Short; }
        \\fn check(buf: []const u8, len: u8) ![]const u8 { try ensure(len + 2 + 1); return buf[0..len]; }
        \\fn hello(hsd: *tls.Decoder) !void { const n = hsd.decode(u8); try hsd.ensure(n + 2 + 1); _ = hsd.slice(n); }
        \\fn table(gpa: Allocator, r: u30) ![]u32 { _ = @as(u64, r); return gpa.alloc(u32, 64 * r); }
        \\fn bytes(gpa: Allocator, r: *Reader) ![]u8 { const c = try r.takeByte(); try r.discardAll(c); return gpa.alloc(u8, c + 1); }
        \\fn skip(r: *Reader, buf: []u8) !void { const n = try r.takeInt(u16, .big); try r.discardAll(n * 4); _ = buf[n..]; }
        \\fn grouped(buf: []const u8, len: u8) !void { try ensure(1 + (len + 2)); _ = buf[0..len]; }
        \\fn wide(len: u8, w: *Writer) !void { try put(len + 1); try w.splatByteAll(' ', len); }
        \\fn put(n: u16) !void { _ = n; }
        \\fn mixed(buf: []const u8, len: u8, extra: u8) !void { try ensure(len * 2 + 1); try ensure(len + 1 + extra); _ = buf[0..len]; }
    ,
        \\2:61 len + 2 + 1 (len u8, overflows at 253)
        \\3:78 n + 2 + 1 (n u8, overflows at 253)
        \\4:82 64 * r (r u30, overflows at 16777216)
        \\5:116 c + 1 (c u8, overflows at 255)
        \\6:93 n * 4 (n u16, overflows at 16384)
        \\7:57 1 + (len + 2) (len u8, overflows at 253)
        \\8:46 len + 1 (len u8, overflows at 255)
        \\10:66 len * 2 (len u8, overflows at 128)
        \\10:91 len + 1 (len u8, overflows at 255)
        \\
    );
}

test "not a narrow sum to widen: a narrow parameter, a generic call, kept narrow, bounded, or no length" {
    try expectNarrows(
        \\fn ensure(amt: usize) error{Short}!void { if (amt > 64) return error.Short; }
        \\fn small(n: u8) void { _ = n; }
        \\fn any(n: anytype) void { _ = n; }
        \\fn bare(len: u8) !void { try ensure(len + 2 + 1); }
        \\fn narrowParam(buf: []const u8, len: u8) void { small(len + 1); any(len + 1); _ = buf[0..len]; }
        \\fn narrowParamPart(buf: []const u8, len: u8, n: u8) void { small(len + 1 - n); _ = buf[0..len]; }
        \\fn generic(r: *Random, buf: []const u8, i: u8, n: u8) u8 { _ = buf[0..i]; return r.intRangeLessThan(u8, i + 1, n); }
        \\fn printType(out: *List, gpa: Allocator, indent: u8) !void {
        \\    try out.appendNTimes(gpa, ' ', indent + 4);
        \\    try printType(out, gpa, indent + 4);
        \\    try out.appendNTimes(gpa, ' ', indent);
        \\}
        \\fn bounded(buf: []const u8, len: u8) !void { if (len > 200) return; try ensure(len + 3); _ = buf[0..len]; }
        \\fn wrapping(buf: []const u8, len: u8) !void { try ensure(len +% 3); try ensure(len - 1); _ = buf[0..len]; }
        \\fn wideOperand(buf: []const u8, len: u32) !void { try ensure(len + 3); _ = buf[0..len]; }
        \\fn tuple(buf: []const u8, len: u8) void { std.debug.print("{d}\n", .{len + 1}); _ = buf[0..len]; }
        \\fn narrowUse(len: u8) !void { small(len); try ensure(len + 1); }
        \\fn genericUse(r: *Random, len: u8) !void { _ = r.intRangeLessThan(u8, len, 9); try ensure(len + 1); }
        \\fn otherLength(buf: []const u8, len: u8, n: u8) !void { try ensure(len + 1); _ = buf[0..n]; }
    , "");
}
