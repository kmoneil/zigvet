//! Rule thirty-six, capped: arithmetic straight on `@min(x, N)`, which
//! Zig computes in the narrow type `@min` gives its result, past what
//! that type holds.
//!
//!     const adjust = 2 * @min(h.*, 11);
//!
//! `@min` with a comptime-known bound types its result as the narrowest
//! unsigned integer that holds the most it can return: `@min(h, 11)`, with
//! `h: u32`, is a `u4`. A constant in arithmetic with it takes that type
//! too, so `2 * @min(h, 11)` is computed in `u4` and overflows for every
//! `h` of 8 or more: a panic in Debug and ReleaseSafe, a wrong value in
//! ReleaseFast. A result location does not widen it (`const a: u32 = 2 *
//! @min(h, 11);` overflows the same), and `<<` drops the bits it shifts
//! out in every build mode.
//!
//! What is reported is a `@min` call with an argument that is a number
//! literal, a constant the file sets to one, an array's `.len` (#364), or
//! `+`, `-`, `*`, `/`, `<<` or `>>` on these (`max_threads - 1`, #381)
//! (a bound), and one that is
//! not and that the file shows unsigned (by its type, a `.len`, a capture
//! of a slice whose type it writes, `h.*` of `|*h|`), under `+`, `*` or
//! `<<` by a number literal, a constant the file sets to one with no
//! type written (which takes the narrow type as a literal does), or
//! `@sizeOf(T)` or `@bitSizeOf(T)` of a type it can size (#365), or
//! arithmetic on these that writes no type, through
//! parentheses and more such arithmetic, when the most it can reach passes
//! the narrow type's largest value. That type is the narrowest unsigned
//! integer that holds the least of the bounds and of the largest values of
//! the arguments declared unsigned (`u4` for 11). Times 2 or more, or
//! shifted by 1 or more, that is always past it.
//!
//! The same arithmetic one step later is reported too (#350): on a use of a
//! `const` whose whole initializer is such a call, with no type written.
//! The local has the call's narrow type, so `const chunks = @min(n / 32,
//! 173);` is a `u8` and `chunks * 32` overflows from 8. Written with its
//! type, `const chunks: usize = ...`, the local widens the result and is
//! the fix.
//!
//! Not reported: an argument the file shows signed or a float, which
//! `@min` keeps (`@min` of an `i32` and 11 is an `i32`), by its type or by
//! an initializer that can only make a float (`const root = @sqrt(x)`,
//! #345); one whose type the file does not show, which may be a float
//! too: a field of a struct from another file (`one.ratio` of `one:
//! other.Low`, #359), a call's result, an `anytype`; a constant past the
//! narrow type (`@min(n, 1) * 255`), which Zig rejects for an integer, so
//! the code is never compiled; `+%`, `*%`, `+|`, `*|` and `<<|`, which wrap
//! or saturate on purpose; an operand that is not a constant, whose type
//! the arithmetic takes when it is wider; and arithmetic Zig does at
//! comptime, where an overflow is a compile error: under `comptime`, in a
//! type `@Int`, `@Type` or `@Vector` makes, an array type's length, a
//! container-level declaration, or with an argument that is a `comptime`
//! parameter; and in `@TypeOf`, which is never run.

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

/// Appends a finding for every sum, product or shift of a constant and a
/// `@min` call that its narrow type cannot hold. Everything is allocated
/// with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var sizer: Sizer = .{ .arena = arena, .t = t };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
            else => continue,
        }
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@min")) continue;
        if (atComptime(t, node)) continue;
        const min = try Min.of(&sizer, node) orelse continue;
        if (try min.overflow(&sizer, node)) |past| {
            try findings.append(arena, try found(arena, tree, min, past, null));
            continue;
        }
        try onLocal(&sizer, min, findings);
    }
}

/// Appends a finding for every sum, product or shift of a constant and a
/// use of the local that `min`'s call is all of with no type written: the
/// local has the call's narrow type, so the arithmetic on it is computed
/// there as it is straight on the call (#350).
fn onLocal(z: *Sizer, min: Min, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const t = z.t;
    const tree = t.tree;
    const decl_node = inferredLocal(t, min.call) orelse return;
    const local = tree.fullVarDecl(decl_node).?;
    const name = tree.tokenSlice(local.ast.mut_token + 1);
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, t.parents[@backingInt(decl_node)].unwrap() orelse return) orelse return;
    var mentioning = t.mentioning(statements, name);
    while (mentioning.next()) |place| {
        var nodes = t.within(statements[place], .everything);
        while (nodes.next()) |use| {
            if (tree.nodeTag(use) != .identifier) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(use)), name)) continue;
            const decl = t.constDecl(use) orelse continue;
            if (decl.ast.mut_token != local.ast.mut_token) continue;
            if (atComptime(t, use)) continue;
            const past = try min.overflow(z, use) orelse continue;
            try findings.append(z.arena, try found(z.arena, tree, min, past, name));
        }
    }
}

/// The finding for the arithmetic `past` on `min`'s call, or on `local`,
/// the name of the local that takes the call's type.
fn found(arena: Allocator, tree: *const Ast, min: Min, past: Past, local: ?[]const u8) Allocator.Error!Finding {
    return .{
        .offset = tree.tokenStart(tree.firstToken(past.node)),
        .hint = try hint(arena, tree, min, past.most, local),
        .detail = .{ .capped = .{
            .expression = tree.getNodeSource(past.node),
            .call = tree.getNodeSource(min.call),
            .operand = tree.getNodeSource(min.operand),
            .local = local,
            .bits = min.bits(),
            .largest = min.largest,
            .from = past.from,
            .shifted = past.shifted,
            .least = if (past.least) |step| .{ .operand = tree.getNodeSource(step.least.?), .value = step.k } else null,
        } },
    };
}

/// The fix, written out: `@as(u32, @min(h.*, 11))`, with a type that holds
/// the arithmetic, which comes to `most`: the operand's when the file shows
/// it and it does, and `usize` for a `.len`; for a `local` that takes the
/// call's type, its declaration with that type written.
fn hint(arena: Allocator, tree: *const Ast, min: Min, most: u128, local: ?[]const u8) Allocator.Error![]const u8 {
    const call = tree.getNodeSource(min.call);
    const wide: ?[]const u8 = if (min.declared) |declared| holding(tree, declared, most) else if (isLen(tree, min.operand)) "usize" else null;
    if (local) |name| {
        if (wide) |type_name| {
            return arena.print("write the local's type, which widens the call's result before the arithmetic: `const {s}: {s} = {s};`", .{ name, type_name, call });
        }
        return arena.print("write the local's type, which widens the call's result before the arithmetic: `const {s}: T = {s};` with `T` the type of `{s}`", .{ name, call, tree.getNodeSource(min.operand) });
    }
    if (wide) |name| {
        return arena.print("widen it before the arithmetic, `@as({s}, {s})`, or give it a local declared `{s}`", .{ name, call, name });
    }
    return arena.print("widen it before the arithmetic, `@as(T, {s})` with `T` the type of `{s}`, or give it a local declared so", .{ call, tree.getNodeSource(min.operand) });
}

/// `declared`, an unsigned type, when it holds `most`, and otherwise the
/// first of `u8`, `u16`, `u32` and `u64` that does: of a `u8`, the call is
/// computed in a `u8` already when its bound is 128 or more.
fn holding(tree: *const Ast, declared: Node.Index, most: u128) []const u8 {
    const needed = 128 - @clz(most);
    if (needed <= ints.unsignedBits(tree, declared) orelse 0) return tree.getNodeSource(declared);
    return if (needed <= 8) "u8" else if (needed <= 16) "u16" else if (needed <= 32) "u32" else "u64";
}

/// The declaration `call` is the whole initializer of, through
/// parentheses, when it writes no type: the local then has the call's
/// narrow type. A typed one widens. Its uses are found by `constDecl`,
/// which leaves a `var` out.
fn inferredLocal(t: Types, call: Node.Index) ?Node.Index {
    const tree = t.tree;
    var child = call;
    var up = t.parents[@backingInt(call)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        if (tree.nodeTag(parent) == .grouped_expression) continue;
        const decl = tree.fullVarDecl(parent) orelse return null;
        if (decl.ast.init_node.unwrap() != child) return null;
        if (decl.ast.type_node != .none) return null;
        return parent;
    }
    return null;
}

/// A `@min` call with a constant bound, and what it can return.
const Min = struct {
    call: Node.Index,
    /// The first argument that is not a constant.
    operand: Node.Index,
    /// Its declared type, when the file shows an unsigned one.
    declared: ?Node.Index,
    /// The most the call can return: the least of the bounds and of the
    /// declared arguments' largest values.
    largest: u64,

    /// `call`, a `@min`, when one of its arguments is a constant and one
    /// is not, and each that is not is shown unsigned.
    fn of(z: *Sizer, call: Node.Index) Allocator.Error!?Min {
        var buffer: [2]Node.Index = undefined;
        var args: Args = .{};
        for (z.t.tree.builtinCallParams(&buffer, call).?) |param| {
            if (!try args.add(z, param)) return null;
        }
        const most = @min(args.bound orelse return null, args.largest);
        if (most == 0) return null;
        return .{ .call = call, .operand = args.operand orelse return null, .declared = args.declared, .largest = most };
    }

    /// What `of` gathers from a call's arguments.
    const Args = struct {
        /// The least of the constants.
        bound: ?u64 = null,
        /// The first argument that is not a constant, and its declared
        /// unsigned type, the first shown.
        operand: ?Node.Index = null,
        declared: ?Node.Index = null,
        /// The least of the declared types' largest values.
        largest: u64 = std.math.maxInt(u64),

        /// Takes `param` in; false when it keeps the call from narrowing
        /// to an unsigned type, or may: a float, a negative number or one
        /// past 64 bits, or an argument the file does not show unsigned,
        /// which may be signed or a float (#359).
        fn add(a: *Args, z: *Sizer, param: Node.Index) Allocator.Error!bool {
            const t = z.t;
            switch (try constant(z, param, true, 0)) {
                .value => |value| a.bound = @min(a.bound orelse value, value),
                .other, .at_least => return false,
                .none => {
                    if (ints.signOf(t, param, 0) != .unsigned) return false;
                    if (comptimeKnown(t, param)) return false;
                    if (ints.declaredType(t, param, 0)) |declared| if (ints.unsignedBits(t.tree, declared)) |n| {
                        if (n < 64) a.largest = @min(a.largest, (@as(u64, 1) << @intCast(n)) - 1);
                        a.declared = a.declared orelse declared;
                    };
                    a.operand = a.operand orelse param;
                },
            }
            return true;
        }
    };

    /// The bits of the narrowest unsigned integer that holds `largest`.
    fn bits(m: Min) u16 {
        return 64 - @clz(m.largest);
    }

    /// The most that type holds.
    fn top(m: Min) u64 {
        return std.math.shl(u64, 1, m.bits()) -% 1;
    }

    /// Where the arithmetic around `start`, the call or a use of a local
    /// that has its type, first passes that type, through parentheses and
    /// `+`, `*` or `<<` by a constant, and the least value of the call
    /// from which it does.
    fn overflow(m: Min, z: *Sizer, start: Node.Index) Allocator.Error!?Past {
        const t = z.t;
        const most = m.top();
        var steps: [8]Step = undefined;
        var count: usize = 0;
        var child = start;
        var up = t.parents[@backingInt(child)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = t.parents[@backingInt(parent)].unwrap();
        }) {
            if (t.tree.nodeTag(parent) == .grouped_expression) continue;
            if (count == steps.len) return null;
            steps[count] = try m.step(z, parent, child) orelse return null;
            count += 1;
            const reached = apply(steps[0..count], m.largest);
            if (reached > most) {
                return .{ .node = parent, .most = reached, .from = first(steps[0..count], m.largest, most), .shifted = steps[count - 1].tag == .shl, .least = leastStep(steps[0..count]) };
            }
        }
        return null;
    }

    /// `parent`, around `child`, as a step of the arithmetic on the call:
    /// `+`, `*` or `<<` by a constant the call's type can hold, the call's
    /// side shifted. Null for anything else.
    fn step(m: Min, z: *Sizer, parent: Node.Index, child: Node.Index) Allocator.Error!?Step {
        const tree = z.t.tree;
        const tag = tree.nodeTag(parent);
        if (tag != .add and tag != .mul and tag != .shl) return null;
        const lhs, const rhs = tree.nodeData(parent).node_and_node;
        // `k << @min(...)` shifts the constant, a comptime_int.
        if (tag == .shl and lhs != child) return null;
        const operand = if (lhs == child) rhs else lhs;
        const k: u64, const least = switch (try constant(z, operand, false, 0)) {
            .value => |value| .{ value, false },
            .at_least => |value| .{ value, true },
            else => return null,
        };
        // Past the type, Zig rejects the constant for an integer.
        if (k > m.top() or (tag == .shl and k >= m.bits())) return null;
        return .{ .tag = tag, .k = k, .least = if (least) operand else null };
    }
};

/// A step of the arithmetic: `+`, `*` or `<<` by `k`, and the operand
/// when `k` is only the least it can be (`@sizeOf(Info)`).
const Step = struct { tag: Node.Tag, k: u64, least: ?Node.Index = null };

/// Where `Min.overflow` found the arithmetic past the type.
const Past = struct {
    node: Node.Index,
    /// What the arithmetic comes to at the most the call returns.
    most: u128,
    /// The least value of the call from which it is past.
    from: u64,
    /// Whether the last step is a shift, which drops bits rather than
    /// overflowing.
    shifted: bool,
    /// The first step taken at its least, which may pass the type from a
    /// smaller value of the call than `from`.
    least: ?Step = null,
};

/// The first of `steps` whose constant is only its least.
fn leastStep(steps: []const Step) ?Step {
    for (steps) |step| if (step.least != null) return step;
    return null;
}

/// `steps` applied to `value`, in a type wide enough for any of them.
fn apply(steps: []const Step, value: u64) u128 {
    var v: u128 = value;
    for (steps) |step| {
        v = switch (step.tag) {
            .add => v +| step.k,
            .mul => v *| step.k,
            .shl => if (step.k >= 64) std.math.maxInt(u128) else v *| (@as(u128, 1) << @intCast(step.k)),
            else => unreachable,
        };
    }
    return v;
}

/// The least value up to `largest` that `steps` take past `top`.
fn first(steps: []const Step, largest: u64, top: u64) u64 {
    var lo: u64 = 0;
    var hi: u64 = largest;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (apply(steps, mid) > top) hi = mid else lo = mid + 1;
    }
    return lo;
}

/// Whether `node` is `x.len`, or that over a number literal (`x.len / 32`),
/// a `usize` too.
fn isLen(tree: *const Ast, node: Node.Index) bool {
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .field_access => return std.mem.eql(u8, tree.tokenSlice(tree.nodeData(n).node_and_token[1]), "len"),
        .div => {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            return tree.nodeTag(ints.unparen(tree, rhs)) == .number_literal and isLen(tree, lhs);
        },
        else => return false,
    }
}

/// Whether Zig evaluates `node` at comptime, or never, as the syntax
/// shows: under `comptime`, in `@TypeOf`, in a type `@Int`, `@Type` or
/// `@Vector` makes, in an array type's length, or in a container-level
/// declaration. An overflow there is a compile error, or never happens.
fn atComptime(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    const builtins = [_][]const u8{ "@TypeOf", "@Int", "@Type", "@Vector" };
    var child = node;
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        switch (tree.nodeTag(parent)) {
            .@"comptime" => return true,
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                const name = tree.tokenSlice(tree.nodeMainToken(parent));
                for (builtins) |builtin| if (std.mem.eql(u8, name, builtin)) return true;
            },
            .array_type, .array_type_sentinel => if (tree.fullArrayType(parent).?.ast.elem_count == child) return true,
            .fn_decl, .test_decl => return false,
            else => {},
        }
    }
    return true;
}

/// Whether the argument `param` is known at comptime as the syntax shows:
/// it is a `comptime` parameter of the function around it. One that names
/// `comptime_int` (`math.divCeil(comptime_int, 64, 8)`, `n: comptime_int`)
/// is not shown unsigned, and `Args.add` leaves it out before this.
fn comptimeKnown(t: Types, param: Node.Index) bool {
    const tree = t.tree;
    const n = ints.unparen(tree, param);
    if (tree.nodeTag(n) != .identifier) return false;
    const name = tree.tokenSlice(tree.nodeMainToken(n));
    var up = t.parents[@backingInt(n)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        if (tree.nodeTag(parent) != .fn_decl) continue;
        var buffer: [1]Node.Index = undefined;
        var params = tree.fullFnProto(&buffer, tree.nodeData(parent).node_and_node[0]).?.iterate(tree);
        while (params.next()) |p| {
            const token = p.name_token orelse continue;
            if (std.mem.eql(u8, tree.tokenSlice(token), name)) {
                return if (p.comptime_noalias) |marker| tree.tokenTag(marker) == .keyword_comptime else false;
            }
        }
        return false;
    }
    return false;
}

/// What `constant` finds a node to be.
const Constant = union(enum) {
    /// Not a constant.
    none,
    /// A whole number that fits 64 bits.
    value: u64,
    /// At least this whole number: `@sizeOf(T)` of a type whose size the
    /// target or a struct's padding may make more (`usize`, a struct the
    /// file declares). Good as an operand, whose least already passes the
    /// type or not; not as a bound, which has to be exact to give it.
    at_least: u64,
    /// A float, a negative number or one past 64 bits.
    other,

    /// The whole number, exact or a least; null for the rest.
    fn number(c: Constant) ?u64 {
        return switch (c) {
            .value, .at_least => |n| n,
            .none, .other => null,
        };
    }
};

/// `node` as a constant: a number literal, or a name the function or a
/// container around it declares `const` with one, typed (only when
/// `typed`, and only as an unsigned integer) or not, or arithmetic on
/// constants (`max_threads - 1`).
fn constant(z: *Sizer, node: Node.Index, typed: bool, depth: u8) Allocator.Error!Constant {
    const t = z.t;
    const tree = t.tree;
    if (depth > 4) return .none;
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .number_literal => return switch (std.zig.parseNumberLiteral(tree.tokenSlice(tree.nodeMainToken(n)))) {
            .int => |value| .{ .value = value },
            else => .other,
        },
        .negation => return if (tree.nodeTag(ints.unparen(tree, tree.nodeData(n).node)) == .number_literal) .other else .none,
        .identifier => {
            const decl = t.constDecl(n) orelse return .none;
            if (decl.ast.type_node.unwrap()) |type_node| {
                if (!typed) return .none;
                if (ints.signOfType(tree, type_node) != .unsigned) return .none;
            }
            return constant(z, decl.ast.init_node.unwrap() orelse return .none, typed, depth + 1);
        },
        // Typed `usize`, so a bound alone: as an operand it widens.
        .field_access => return if (typed) try arrayLen(z, n, depth) else .none,
        .builtin_call_two, .builtin_call_two_comma => return sizeConstant(z, n, depth),
        else => return folded(z, n, typed, depth),
    }
}

/// `a + b`, `a - b`, `a * b`, `a / b`, `a << b` or `a >> b` of two
/// constants, which Zig works out at comptime (#381): `max_threads - 1`
/// is 15 and narrows `@min` as `15` does. None for another node, or when
/// a side is not a constant. Below zero, past 64 bits or divided by zero,
/// it is `other`. A side known only at its least gives a least, as each
/// of these grows with its left side and with its right; but `-`, `/`
/// and `>>` shrink with their right, so a least there is `other`.
fn folded(z: *Sizer, node: Node.Index, typed: bool, depth: u8) Allocator.Error!Constant {
    const t = z.t;
    const tree = t.tree;
    const tag = tree.nodeTag(node);
    const shrinks = switch (tag) {
        .add, .mul, .shl => false,
        .sub, .div, .shr => true,
        else => return .none,
    };
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    const a = try constant(z, lhs, typed, depth + 1);
    const b = try constant(z, rhs, typed, depth + 1);
    if (a == .none or b == .none) return .none;
    if (b == .at_least and shrinks) return .other;
    const x = a.number() orelse return .other;
    const y = b.number() orelse return .other;
    const result = ints.operate(tag, x, y) orelse return .other;
    return if (a == .at_least or b == .at_least) .{ .at_least = result } else .{ .value = result };
}

/// `@sizeOf(T)` or `@bitSizeOf(T)` as a constant, a `comptime_int` as a
/// literal is (#365): its value for a type whose size is the same on
/// every target, at least so much for one the target or padding may make
/// more. None for another builtin, or a type the file does not size.
fn sizeConstant(z: *Sizer, node: Node.Index, depth: u8) Allocator.Error!Constant {
    const t = z.t;
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(node));
    var buffer: [2]Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node).?;
    if (params.len != 1) return .none;
    const size = if (std.mem.eql(u8, name, "@sizeOf"))
        try typeSize(z, params[0], depth)
    else if (std.mem.eql(u8, name, "@bitSizeOf"))
        typeBits(tree, params[0])
    else
        return .none;
    const s = size orelse return .none;
    return if (s.exact) .{ .value = s.bytes } else .{ .at_least = s.bytes };
}

/// A type's size, as the syntax shows it: `bytes` on every target when
/// `exact`, else at least `bytes`.
const Size = struct { bytes: u64, exact: bool };

/// What sizes the file's types: a struct is sized once at each depth, not
/// for every field of its type, which made three of n fields each, one in
/// another, n * n * n (#465).
const Sizer = struct {
    arena: Allocator,
    t: Types,
    structs: std.AutoHashMapUnmanaged(struct { Node.Index, u8 }, ?Size) = .empty,
};

/// What `@sizeOf` gives for the type `type_expr`: a scalar's
/// (`scalarSize`), an array's (its length, and one more for a sentinel,
/// times its element's), a pointer's (at least 2 bytes, a slice's 4), or
/// a struct's the file declares, through a name set to it.
fn typeSize(z: *Sizer, type_expr: Node.Index, depth: u8) Allocator.Error!?Size {
    const t = z.t;
    const tree = t.tree;
    if (depth > 4) return null;
    const n = ints.unparen(tree, type_expr);
    if (tree.fullArrayType(n)) |array| return arraySize(z, array, depth);
    const pointer = if (tree.nodeTag(n) == .optional_type) ints.unparen(tree, tree.nodeData(n).node) else n;
    if (tree.fullPtrType(pointer)) |ptr| return .{ .bytes = if (ptr.size == .slice) 4 else 2, .exact = false };
    var buffer: [2]Node.Index = undefined;
    if (tree.fullContainerDecl(&buffer, n)) |container| {
        if (z.structs.get(.{ n, depth })) |size| return size;
        const size = try structSize(z, container, depth);
        try z.structs.put(z.arena, .{ n, depth }, size);
        return size;
    }
    if (tree.nodeTag(n) != .identifier) return null;
    if (scalarSize(tree.tokenSlice(tree.nodeMainToken(n)))) |size| return size;
    const decl = t.constDecl(n) orelse return null;
    return typeSize(z, decl.ast.init_node.unwrap() orelse return null, depth + 1);
}

fn arraySize(z: *Sizer, array: Ast.full.ArrayType, depth: u8) Allocator.Error!?Size {
    const len = switch (try constant(z, array.ast.elem_count, true, depth + 1)) {
        .value => |value| value,
        else => return null,
    };
    const element = try typeSize(z, array.ast.elem_type, depth + 1) orelse return null;
    const count = std.math.add(u64, len, @intFromBool(array.ast.sentinel != .none)) catch return null;
    return .{ .bytes = std.math.mul(u64, count, element.bytes) catch return null, .exact = element.exact };
}

/// The least size of a struct the file declares: its fields' sizes added,
/// those it can size, since fields do not overlap. Padding may add more.
/// None for a packed struct, a union, an enum or an opaque, sized by
/// other rules.
fn structSize(z: *Sizer, container: Ast.full.ContainerDecl, depth: u8) Allocator.Error!?Size {
    const tree = z.t.tree;
    if (tree.tokenTag(container.ast.main_token) != .keyword_struct) return null;
    if (container.layout_token) |layout| if (tree.tokenTag(layout) == .keyword_packed) return null;
    var bytes: u64 = 0;
    for (container.ast.members) |member| {
        const field = tree.fullContainerField(member) orelse continue;
        if (field.comptime_token != null) continue;
        const size = try typeSize(z, field.ast.type_expr.unwrap() orelse continue, depth + 1) orelse continue;
        bytes +|= size.bytes;
    }
    return .{ .bytes = bytes, .exact = false };
}

/// What `@sizeOf` gives for the scalar type `name`: exact for an integer
/// of a fixed width up to 128 bits (the bytes that hold it, rounded up to
/// a power of two), a float but `f80`, `bool` and `c_char`; at least so
/// much for the rest, whose size the target decides (`usize`, `c_int`).
fn scalarSize(name: []const u8) ?Size {
    if (intBits(name)) |bits| {
        if (bits == 0) return .{ .bytes = 0, .exact = true };
        if (bits > 128) return .{ .bytes = (@as(u64, bits) + 7) / 8, .exact = false };
        return .{ .bytes = std.math.ceilPowerOfTwoAssert(u64, (@as(u64, bits) + 7) / 8), .exact = true };
    }
    const sizes = [_]struct { []const u8, u64, bool }{
        .{ "bool", 1, true },        .{ "c_char", 1, true },       .{ "f16", 2, true },
        .{ "f32", 4, true },         .{ "f64", 8, true },          .{ "f128", 16, true },
        .{ "f80", 10, false },       .{ "usize", 2, false },       .{ "isize", 2, false },
        .{ "c_short", 2, false },    .{ "c_ushort", 2, false },    .{ "c_int", 2, false },
        .{ "c_uint", 2, false },     .{ "c_long", 4, false },      .{ "c_ulong", 4, false },
        .{ "c_longlong", 8, false }, .{ "c_ulonglong", 8, false },
    };
    for (sizes) |entry| if (std.mem.eql(u8, name, entry[0])) return .{ .bytes = entry[1], .exact = entry[2] };
    return null;
}

/// What `@bitSizeOf` gives for the scalar type `type_expr`: an integer's
/// width, `bool`'s 1, a float's bits, and at least 16 for `usize` and
/// `isize`. Not an aggregate's, which Zig refuses for an extern struct.
fn typeBits(tree: *const Ast, type_expr: Node.Index) ?Size {
    const n = ints.unparen(tree, type_expr);
    if (tree.nodeTag(n) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(n));
    if (intBits(name)) |bits| return .{ .bytes = bits, .exact = true };
    if (std.mem.eql(u8, name, "bool")) return .{ .bytes = 1, .exact = true };
    if (std.mem.eql(u8, name, "usize") or std.mem.eql(u8, name, "isize")) return .{ .bytes = 16, .exact = false };
    if (name.len > 1 and name[0] == 'f') {
        const bits = std.fmt.parseInt(u16, name[1..], 10) catch return null;
        for ([_]u16{ 16, 32, 64, 80, 128 }) |float| if (bits == float) return .{ .bytes = bits, .exact = true };
    }
    return null;
}

/// The width of the integer type `name` (`u24`, `i7`), when it names one.
fn intBits(name: []const u8) ?u16 {
    if (name.len < 2 or (name[0] != 'u' and name[0] != 'i')) return null;
    for (name[1..]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u16, name[1..], 10) catch null;
}

/// `x.len` as a constant when `x` is an array, or a pointer to one, of a
/// type the file writes (`buf` of `var buf: [256]u64`, a parameter
/// `p: *const [256]u8`, a field `buf: [N]u8`): its length, known at
/// comptime though typed `usize`, so `@min(n, buf.len)` narrows as
/// `@min(n, 256)` does (#364). A sentinel is not counted. A slice's is
/// not a constant.
fn arrayLen(z: *Sizer, node: Node.Index, depth: u8) Allocator.Error!Constant {
    const t = z.t;
    const tree = t.tree;
    const object, const field = tree.nodeData(node).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(field), "len")) return .none;
    const declared = ints.unparen(tree, ints.declaredType(t, object, 0) orelse return .none);
    const array = tree.fullArrayType(types.pointee(tree, declared) orelse declared) orelse return .none;
    return constant(z, array.ast.elem_count, true, depth + 1);
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col expression (u<bits> of largest, past from n)`, in source
/// order, with `shifted` for a shift.
fn expectCapped(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const c = finding.detail.capped;
        try out.writer.print("{d}:{d} {s} (u{d} of {d}, past from {d}{s}", .{ loc.line + 1, loc.column + 1, c.expression, c.bits, c.largest, c.from, if (c.shifted) ", shifted" else "" });
        if (c.least) |least| try out.writer.print(", {s} at least {d}", .{ least.operand, least.value });
        try out.writer.writeAll(")\n");
    }
    try expect.findings(@src(), expected, out.written());
}

test "arithmetic on @min past the narrow type it gives (#314)" {
    try expectCapped(
        \\fn weigh(histogram: *[256]u32) void { for (histogram) |*h| h.* += 2 * @min(h.*, 11); }
        \\fn labels(xs: []const u8, other: *const [4]u8) []const u8 { return other[0 .. @min(xs.len, 3) + 1]; }
        \\fn scaled(n: usize) usize { return @min(n, 100) << 2; }
        \\fn nested(n: u32) u32 { return (@min(n, 11) + 1) * 2; }
        \\const max_depth = 20;
        \\fn named(d: u32) u32 { return @min(d, max_depth) * 3; }
        \\fn local(d: u32) u32 { const cap = 7; const k = 2; return k * @min(d, cap); }
        \\fn three(a: u32, b: u32) u32 { return @min(a, b, 15) + 1; }
        \\fn narrower(b: u8) u8 { return @min(b, 1000) * 2; }
        \\fn typedBound(n: u32) u32 { const most: u32 = 11; return @min(n, most) * 2; }
        \\fn result(h: u32) u32 { const a: u32 = 2 * @min(h, 11); return a; }
    ,
        \\1:67 2 * @min(h.*, 11) (u4 of 11, past from 8)
        \\2:79 @min(xs.len, 3) + 1 (u2 of 3, past from 3)
        \\3:36 @min(n, 100) << 2 (u7 of 100, past from 32, shifted)
        \\4:32 (@min(n, 11) + 1) * 2 (u4 of 11, past from 7)
        \\6:31 @min(d, max_depth) * 3 (u5 of 20, past from 11)
        \\7:59 k * @min(d, cap) (u3 of 7, past from 4)
        \\8:39 @min(a, b, 15) + 1 (u4 of 15, past from 15)
        \\9:32 @min(b, 1000) * 2 (u8 of 255, past from 128)
        \\10:58 @min(n, most) * 2 (u4 of 11, past from 8)
        \\11:40 2 * @min(h, 11) (u4 of 11, past from 8)
        \\
    );
}

test "a bound of 2^63 or more, whose narrow type is all of 64 bits (#455)" {
    try expectCapped(
        \\fn past(w: u128) u128 { return @min(w, 0xffff_ffff_ffff_ffff) + 1; }
        \\fn doubled(w: u128) u128 { return @min(w, 1 << 63) * 2; }
        \\fn shifted(w: u128) u128 { return @min(w, 1 << 63) << 1; }
        \\fn low(w: u128) u64 { return @min(w, 0xffff_ffff_ffff_ffff); }
        \\fn half(n: usize) usize { return @min(n, 1 << 63); }
        \\fn room(w: u128) u128 { return @min(w, 1 << 63) + 1; }
        \\fn size(n: usize) usize { return @min(n, 5) * @sizeOf([0xffff_ffff_ffff_ffff:0]u8); }
        \\fn sizes(n: usize) usize { return @min(n, 5) * @sizeOf([0xffff_ffff_ffff_ffff]u64); }
    ,
        \\1:32 @min(w, 0xffff_ffff_ffff_ffff) + 1 (u64 of 18446744073709551615, past from 18446744073709551615)
        \\2:35 @min(w, 1 << 63) * 2 (u64 of 9223372036854775808, past from 9223372036854775808)
        \\3:35 @min(w, 1 << 63) << 1 (u64 of 9223372036854775808, past from 9223372036854775808, shifted)
        \\
    );
}

test "the hint names a type that holds the arithmetic, the operand's own when it does (#507)" {
    const code =
        \\fn a(n: u8) u32 { return @min(n, 100) * 2; }
        \\fn b(n: u8) u32 { return @min(n, 200) * 4; }
        \\fn c(n: u4) u32 { return @min(n, 12) * 2; }
        \\fn d(n: u16) u32 { return @min(n, 60_000) * 2; }
        \\fn e(n: u32) u64 { return @min(n, 4_000_000_000) * 2; }
        \\fn f(n: usize) usize { return @min(n, 200) * 4; }
        \\fn g(n: u8) u32 { const most = @min(n, 200); return most + 100; }
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree: Ast = try .parse(arena, code, .{});
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena, try .init(arena, &tree), &findings);
    const written = [_][]const u8{ "`@as(u8, @min(n, 100))`", "`@as(u16, @min(n, 200))`", "`@as(u8, @min(n, 12))`", "`@as(u32, @min(n, 60_000))`", "`@as(u64, @min(n, 4_000_000_000))`", "`@as(T, @min(n, 200))` with `T` the type of `n`", "`const most: u16 = @min(n, 200);`" };
    try std.testing.expectEqual(written.len, findings.items.len);
    for (written, findings.items) |hinted, finding| {
        if (std.mem.find(u8, finding.hint, hinted) != null) continue;
        std.debug.print("no {s} in: {s}\n", .{ hinted, finding.hint });
        return error.TestExpectedEqual;
    }
}

test "not past it: widened, room left, signed, a float, a typed or runtime operand, wrapping" {
    try expectCapped(
        \\fn widened(h: u32) u32 { return 2 * @as(u32, @min(h, 11)); }
        \\fn local(h: u32) u32 { const first: u32 = @min(h, 11); return 2 * first; }
        \\fn room(h: u32) u32 { return @min(h, 11) + 4; }
        \\fn signed(d: i32) i32 { return @min(d, 100) * 2; }
        \\fn float(cov: f32) f32 { return @round(@min(cov, 1) * 255); }
        \\fn unknownFloat(p: anytype) f32 { return @round(@min(@abs(p.winding), 1) * 255); }
        \\fn floatBound(x: f32) f32 { return @min(x, 1.5) * 2; }
        \\fn inferred(most: u64, w: f64) f64 { const root = @sqrt(@as(f64, @floatFromInt(most)) / w); return @floor(@min(root, 1000) * 100); }
        \\fn rounded(x: f64) f64 { const r = @round(x); return @min(r, 11) * 2; }
        \\fn cast(n: u32) f32 { const f = @floatFromInt(n); return @min(f, 11) * 2; }
        \\fn negative(x: u32) i64 { return @min(x, -1) * 2; }
        \\fn runtime(h: u32, k: u32) u32 { return k * @min(h, 11); }
        \\const scale: u32 = 2;
        \\fn typedScale(h: u32) u32 { return scale * @min(h, 11); }
        \\fn wrapping(h: u32) u4 { return @min(h, 11) *% 2; }
        \\fn saturating(h: u32) u4 { return @min(h, 11) +| 9; }
        \\fn constant() u32 { return @min(20, 11) * 2; }
        \\fn byOne(h: u32) u32 { return @min(h, 11) * 1; }
        \\fn pastType(n: u32) u32 { return @min(n, 1) * 255; }
        \\fn zero(h: u32) u32 { return @min(h, 0) + 0; }
        \\fn shifted(h: u32) u32 { return 1 << @min(h, 3); }
        \\fn minus(h: u32) u32 { return (@min(h, 11) - 1) * 2; }
        \\fn notMin(h: u32) u32 { return @max(h, 11) * 2; }
        \\fn varBound(h: u32) u32 { var b: u32 = 11; b += 0; return @min(h, b) * 2; }
    , "");
}

test "not past it: an argument whose type the file does not show, which may be a float (#359)" {
    try expectCapped(
        \\const other = @import("other.zig");
        \\fn imported(one: other.Low) f64 { return @min(one.ratio, 21) * 10; }
        \\fn fromCall(buf: []other.Low) u32 { var sum: u32 = 0; for (other.low(buf)) |one| sum += @as(u32, @trunc(@min(one.ratio, 21) * 10)); return sum; }
        \\fn result(s: other.Stats) f64 { return @min(s.mean(), 21) * 10; }
        \\fn any(x: anytype) @TypeOf(x) { return @min(x, 21) * 10; }
        \\fn local(one: other.Low) f64 { const c = @min(one.ratio, 21); return c * 10; }
    , "");
}

test "an argument the file shows unsigned: a capture, by value or by pointer" {
    try expectCapped(
        \\fn byValue(xs: []const u32) u32 { var sum: u32 = 0; for (xs) |x| sum += 2 * @min(x, 11); return sum; }
        \\fn byPointer(xs: []u32) void { for (xs) |*x| x.* = 2 * @min(x.*, 11); }
        \\fn second(xs: []const f64, ys: []u32) void { for (xs, ys) |_, *y| y.* = 2 * @min(y.*, 11); }
        \\fn firstFloat(xs: []f64, ys: []const u32) void { for (xs, ys) |*x, _| x.* = 2 * @min(x.*, 11); }
    ,
        \\1:73 2 * @min(x, 11) (u4 of 11, past from 8)
        \\2:52 2 * @min(x.*, 11) (u4 of 11, past from 8)
        \\3:73 2 * @min(y.*, 11) (u4 of 11, past from 8)
        \\
    );
}

test "arithmetic on a const set to @min with no type written, which has the narrow type (#350)" {
    try expectCapped(
        \\fn walk(data: []const u8) usize {
        \\    var rest = data;
        \\    var steps: usize = 0;
        \\    while (rest.len >= 32) {
        \\        const chunks = @min(rest.len / 32, 173);
        \\        rest = rest[chunks * 32 ..];
        \\        steps += 1;
        \\    }
        \\    return steps;
        \\}
        \\fn grouped(n: u32) u32 { const c = (@min(n, 11)); return (c + 1) * 2; }
        \\fn shifted(n: usize) usize { const c = @min(n, 100); return c << 2; }
        \\fn inner(n: u32, deep: bool) u32 { const c = @min(n, 11); if (deep) { return 2 * c; } return c; }
        \\fn named(n: u32) u32 { const cap = 7; const k = 2; const c = @min(n, cap); return k * c; }
        \\fn twice(n: u32, m: u32) u32 { { const c = @min(n, 11); g(c * 2); } const c = @min(m, 100); return c; }
    ,
        \\6:21 chunks * 32 (u8 of 173, past from 8)
        \\11:58 (c + 1) * 2 (u4 of 11, past from 7)
        \\12:61 c << 2 (u7 of 100, past from 32, shifted)
        \\13:78 2 * c (u4 of 11, past from 8)
        \\14:83 k * c (u3 of 7, past from 4)
        \\15:59 c * 2 (u4 of 11, past from 8)
        \\
    );
}

test "a bound that is an array's length, known at comptime (#364)" {
    try expectCapped(
        \\fn copied(in: []const u64) usize { var buf: [256]u64 = undefined; const n = @min(in.len, buf.len); @memcpy(buf[0..n], in[0..n]); return n * 8; }
        \\fn param(in: []const u8, buf: *[16]u8) usize { return @min(in.len, buf.len) * 2; }
        \\fn constPtr(in: []const u8, buf: *const [16]u8) usize { return @min(in.len, buf.len) * 2; }
        \\const N: usize = 100;
        \\fn named(in: []const u8) usize { var buf: [N]u8 = undefined; _ = &buf; return @min(in.len, buf.len) << 2; }
        \\var global: [11]u8 = undefined;
        \\fn container(in: []const u8) usize { return 2 * @min(in.len, global.len); }
        \\const S = struct { buf: [11]u8 };
        \\fn field(in: []const u8, s: *S) usize { return 2 * @min(in.len, s.buf.len); }
        \\fn sentinel(in: []const u8, z: *const [15:0]u8) usize { return @min(in.len, z.len) + 1; }
        \\fn byValue(in: []const u8, buf: [16]u8) usize { return @min(in.len, (buf).len) * 2; }
    ,
        \\1:137 n * 8 (u9 of 256, past from 64)
        \\2:55 @min(in.len, buf.len) * 2 (u5 of 16, past from 16)
        \\3:64 @min(in.len, buf.len) * 2 (u5 of 16, past from 16)
        \\5:79 @min(in.len, buf.len) << 2 (u7 of 100, past from 32, shifted)
        \\7:45 2 * @min(in.len, global.len) (u4 of 11, past from 8)
        \\9:48 2 * @min(in.len, s.buf.len) (u4 of 11, past from 8)
        \\10:64 @min(in.len, z.len) + 1 (u4 of 15, past from 15)
        \\11:56 @min(in.len, (buf).len) * 2 (u5 of 16, past from 16)
        \\
    );
}

test "a product with @sizeOf or @bitSizeOf, a comptime_int (#365)" {
    try expectCapped(
        \\fn filled(in: []const u64) usize { const n = @min(in.len, 256); const bytes = n * @sizeOf(u64); return bytes; }
        \\fn straight(n: usize) usize { return @min(n, 100) * @sizeOf(u32); }
        \\fn bits(n: usize) usize { return @bitSizeOf(u8) * @min(n, 11); }
        \\fn array(n: usize) usize { return @min(n, 11) * @sizeOf([3]u16); }
        \\fn sentinel(n: usize) usize { return @min(n, 11) * @sizeOf([1:0]u8); }
        \\const Word = u32;
        \\fn alias(n: usize) usize { return @min(n, 11) * @sizeOf(Word); }
        \\const sz = @sizeOf(u64);
        \\fn named(n: usize) usize { return @min(n, 11) * sz; }
        \\fn sum(n: usize) usize { return @min(n, 11) + @sizeOf(u64); }
        \\const Info = extern struct { a: u32, b: u16 };
        \\fn padded(n: usize) usize { return @min(n, 256) * @sizeOf(Info); }
        \\fn pointer(n: usize) usize { return @min(n, 100) * @sizeOf(*u8); }
        \\fn word(n: usize) usize { return @min(n, 100) * @sizeOf(usize); }
        \\fn bound(n: usize) usize { return @min(n, @sizeOf(u64)) * 2; }
    ,
        \\1:79 n * @sizeOf(u64) (u9 of 256, past from 64)
        \\2:38 @min(n, 100) * @sizeOf(u32) (u7 of 100, past from 32)
        \\3:34 @bitSizeOf(u8) * @min(n, 11) (u4 of 11, past from 2)
        \\4:35 @min(n, 11) * @sizeOf([3]u16) (u4 of 11, past from 3)
        \\5:38 @min(n, 11) * @sizeOf([1:0]u8) (u4 of 11, past from 8)
        \\7:35 @min(n, 11) * @sizeOf(Word) (u4 of 11, past from 4)
        \\9:35 @min(n, 11) * sz (u4 of 11, past from 2)
        \\10:33 @min(n, 11) + @sizeOf(u64) (u4 of 11, past from 8)
        \\12:36 @min(n, 256) * @sizeOf(Info) (u9 of 256, past from 86, @sizeOf(Info) at least 6)
        \\13:37 @min(n, 100) * @sizeOf(*u8) (u7 of 100, past from 64, @sizeOf(*u8) at least 2)
        \\14:34 @min(n, 100) * @sizeOf(usize) (u7 of 100, past from 64, @sizeOf(usize) at least 2)
        \\15:35 @min(n, @sizeOf(u64)) * 2 (u4 of 8, past from 8)
        \\
    );
}

test "a bound or an operand of arithmetic on constants, worked out at comptime (#381)" {
    try expectCapped(
        \\const max_threads = 16;
        \\fn used(threads: u32, items: usize) usize { const extra = @min(threads - 1, max_threads - 1, items - 1); return extra + 1; }
        \\fn two(threads: u32) usize { return @min(threads - 1, (max_threads - 1)) + 1; }
        \\fn sum(n: u32) u32 { return @min(n, max_threads + 1) * 2; }
        \\fn product(n: u32) u32 { return @min(n, max_threads * 2) * 2; }
        \\fn quotient(n: u32) u32 { return @min(n, max_threads / 2) * 2; }
        \\fn shifted(n: u32) u32 { return @min(n, 1 << 4) * 2; }
        \\fn halved(n: u32) u32 { return @min(n, max_threads >> 1) * 2; }
        \\const typed_max: usize = 16;
        \\fn typed(n: usize) usize { return @min(n, typed_max - 1) + 1; }
        \\fn local(n: u32) u32 { const most = 3 + 4; return @min(n, most) * 2; }
        \\fn len(n: usize) usize { var buf: [16]u8 = undefined; _ = &buf; return @min(n, buf.len - 1) + 1; }
        \\fn operand(n: u32) u32 { return @min(n, 15) + (max_threads - 15); }
        \\fn size(n: usize) usize { return @min(n, 100) * (@sizeOf(usize) * 2); }
    ,
        \\2:113 extra + 1 (u4 of 15, past from 15)
        \\3:37 @min(threads - 1, (max_threads - 1)) + 1 (u4 of 15, past from 15)
        \\4:29 @min(n, max_threads + 1) * 2 (u5 of 17, past from 16)
        \\5:33 @min(n, max_threads * 2) * 2 (u6 of 32, past from 32)
        \\6:34 @min(n, max_threads / 2) * 2 (u4 of 8, past from 8)
        \\7:33 @min(n, 1 << 4) * 2 (u5 of 16, past from 16)
        \\8:32 @min(n, max_threads >> 1) * 2 (u4 of 8, past from 8)
        \\10:35 @min(n, typed_max - 1) + 1 (u4 of 15, past from 15)
        \\11:51 @min(n, most) * 2 (u3 of 7, past from 4)
        \\12:72 @min(n, buf.len - 1) + 1 (u4 of 15, past from 15)
        \\13:33 @min(n, 15) + (max_threads - 15) (u4 of 15, past from 15)
        \\14:34 @min(n, 100) * (@sizeOf(usize) * 2) (u7 of 100, past from 32, (@sizeOf(usize) * 2) at least 4)
        \\
    );
}

test "not past it: constant arithmetic below zero, a size's least as a bound or taken away, a typed operand, a runtime side" {
    try expectCapped(
        \\const max_threads = 16;
        \\fn negative(n: u32) i64 { return @min(n, max_threads - 20) * 2; }
        \\fn zero(n: u32) u32 { return @min(n, max_threads / 0) * 2; }
        \\fn least(n: usize) usize { return @min(n, @sizeOf(usize) - 1) * 2; }
        \\fn takenAway(n: usize) usize { return @min(n, 100) * (8 - @sizeOf(usize)); }
        \\const typed_max: usize = 16;
        \\fn typedOperand(n: usize) usize { return @min(n, 15) + (typed_max - 15); }
        \\fn lenOperand(n: usize) usize { var buf: [4]u8 = undefined; _ = &buf; return @min(n, 15) + (buf.len - 3); }
        \\fn runtime(n: u32, k: u32) u32 { return @min(n, max_threads - k) * 2; }
        \\fn runtimeOperand(n: u32, k: u32) u32 { return @min(n, 15) + (k - 1); }
        \\fn wide(n: u64) u64 { return @min(n, 1 << 64) * 2; }
        \\fn shiftedOut(n: u64) u64 { return @min(n, max_threads >> 64) * 2; }
    , "");
}

test "not past it: a size of one or none, a size the file does not show, a packed struct, @alignOf, a size typed" {
    try expectCapped(
        \\fn byte(n: usize) usize { return @min(n, 100) * @sizeOf(u8); }
        \\fn empty(n: usize) usize { return @min(n, 100) * @sizeOf(u0); }
        \\const other = @import("other.zig");
        \\fn imported(n: usize) usize { return @min(n, 100) * @sizeOf(other.Info); }
        \\const P = packed struct { a: u4, b: u4 };
        \\fn packedStruct(n: usize) usize { return @min(n, 100) * @sizeOf(P); }
        \\const U = union { a: u32, b: u64 };
        \\fn unionType(n: usize) usize { return @min(n, 100) * @sizeOf(U); }
        \\fn aligned(n: usize) usize { return @min(n, 100) * @alignOf(u64); }
        \\const typed: usize = @sizeOf(u64);
        \\fn typedSize(n: usize) usize { return @min(n, 100) * typed; }
        \\fn leastBound(n: usize) usize { return @min(n, @sizeOf(usize)) * 2; }
        \\fn pastType(n: usize) usize { return @min(n, 1) * @sizeOf(u64); }
        \\const Fields = struct { comptime a: u64 = 1, b: u8 };
        \\fn comptimeField(n: usize) usize { return @min(n, 100) * @sizeOf(Fields); }
    , "");
}

test "not past it: a slice's length, a length as the operand, room left" {
    try expectCapped(
        \\fn slice(in: []const u8, buf: []u8) usize { return @min(in.len, buf.len) * 2; }
        \\fn many(in: []const u8, buf: *const []u8) usize { return @min(in.len, buf.len) * 2; }
        \\fn operand(in: []const u8) usize { var buf: [4]u64 = undefined; _ = &buf; const n = @min(in.len, 256); return n * buf.len; }
        \\fn room(in: []const u8, buf: *const [16]u8) usize { return @min(in.len, buf.len) + 15; }
        \\fn other(in: []const u8, buf: *const [16]u8) usize { return @min(in.len, buf.ptr) * 2; }
    , "");
}

test "not past it on a local: typed, a var, room left, widened, another of the name, comptime, a float" {
    try expectCapped(
        \\fn typed(n: u32) u32 { const c: u32 = @min(n, 11); return c * 2; }
        \\fn variable(n: u32) u32 { var c = @min(n, 11); c -= 1; return c * 2; }
        \\fn room(n: u32) u32 { const c = @min(n, 11); return c + 4; }
        \\fn widened(n: u32) u32 { const c = @min(n, 11); return @as(u32, c) * 2; }
        \\fn runtime(n: u32, k: u32) u32 { const c = @min(n, 11); return c * k; }
        \\fn wrapping(n: u32) u4 { const c = @min(n, 11); return c *% 2; }
        \\fn unused(n: u32) u4 { const c = @min(n, 11); return c; }
        \\fn other(n: u32) u32 { const c = 3; return c * 2 + n; }
        \\fn parameter(c: u32) u32 { return c * 2; }
        \\fn typeOf(n: u32) type { const c = @min(n, 11); return @TypeOf(c * 2); }
        \\fn aligned(n: u32) u32 { const c align(@min(n, 4)) = n; return c * 2; }
        \\fn float(x: f64) f64 { const r = @round(x); const c = @min(r, 11); return c * 2; }
        \\fn signed(d: i32) i32 { const c = @min(d, 100); return c * 2; }
    , "");
}

test "not at comptime, nor in @TypeOf: an overflow there is a compile error, or never happens" {
    try expectCapped(
        \\const Block = @Int(.unsigned, @min(math.divCeil(comptime_int, 64, 8) catch unreachable, 256) * 8);
        \\fn typeOf(a: u32) void { _ = @TypeOf(2 * @min(a, 11)); }
        \\fn inComptime(a: u32) void { _ = comptime 2 * @min(a, 11); }
        \\fn arrayLength(a: u32) void { const buf: [2 * @min(a, 11)]u8 = undefined; _ = buf; }
        \\const container = 2 * @min(names.len, 11);
        \\fn param(comptime n: usize) usize { return 2 * @min(n, 11); }
        \\fn named(n: comptime_int) usize { return 2 * @min(n, 11); }
        \\fn runtimeParam(n: usize) usize { return 2 * @min(n, 11); }
    ,
        \\8:42 2 * @min(n, 11) (u4 of 11, past from 8)
        \\
    );
}
