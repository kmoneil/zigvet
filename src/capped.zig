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
//! literal, a constant the file sets to one, or an array's `.len` (#364)
//! (a bound), and one that is
//! not and that the file shows unsigned (by its type, a `.len`, a capture
//! of a slice whose type it writes, `h.*` of `|*h|`), under `+`, `*` or
//! `<<` by a number literal or a constant the file sets to one with no
//! type written (which takes the narrow type as a literal does), through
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
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var t: ?Types = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
            else => continue,
        }
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@min")) continue;
        if (t == null) t = try .init(arena, tree);
        if (atComptime(t.?, node)) continue;
        const min = Min.of(t.?, node) orelse continue;
        if (min.overflow(t.?, node)) |past| {
            try findings.append(arena, try found(arena, tree, min, past, null));
            continue;
        }
        try onLocal(arena, t.?, min, findings);
    }
}

/// Appends a finding for every sum, product or shift of a constant and a
/// use of the local that `min`'s call is all of with no type written: the
/// local has the call's narrow type, so the arithmetic on it is computed
/// there as it is straight on the call (#350).
fn onLocal(arena: Allocator, t: Types, min: Min, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    const local = inferredLocal(t, min.call) orelse return;
    const name = tree.tokenSlice(local.ast.mut_token + 1);
    for (0..tree.nodes.len) |i| {
        const use: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(use) != .identifier) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(use)), name)) continue;
        const decl = constDecl(t, use) orelse continue;
        if (decl.ast.mut_token != local.ast.mut_token) continue;
        if (atComptime(t, use)) continue;
        const past = min.overflow(t, use) orelse continue;
        try findings.append(arena, try found(arena, tree, min, past, name));
    }
}

/// The finding for the arithmetic `past` on `min`'s call, or on `local`,
/// the name of the local that takes the call's type.
fn found(arena: Allocator, tree: *const Ast, min: Min, past: Past, local: ?[]const u8) Allocator.Error!Finding {
    return .{
        .offset = tree.tokenStart(tree.firstToken(past.node)),
        .hint = try hint(arena, tree, min, local),
        .detail = .{ .capped = .{
            .expression = tree.getNodeSource(past.node),
            .call = tree.getNodeSource(min.call),
            .operand = tree.getNodeSource(min.operand),
            .local = local,
            .bits = min.bits(),
            .largest = min.largest,
            .from = past.from,
            .shifted = past.shifted,
        } },
    };
}

/// The fix, written out: `@as(u32, @min(h.*, 11))`, with the operand's
/// type when the file shows it, and `usize` for a `.len`; for a `local`
/// that takes the call's type, its declaration with that type written.
fn hint(arena: Allocator, tree: *const Ast, min: Min, local: ?[]const u8) Allocator.Error![]const u8 {
    const call = tree.getNodeSource(min.call);
    const wide: ?[]const u8 = if (min.declared) |declared| tree.getNodeSource(declared) else if (isLen(tree, min.operand)) "usize" else null;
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

/// The declaration `call` is the whole initializer of, through
/// parentheses, when it writes no type: the local then has the call's
/// narrow type. A typed one widens. Its uses are found by `constDecl`,
/// which leaves a `var` out.
fn inferredLocal(t: Types, call: Node.Index) ?Ast.full.VarDecl {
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
        return decl;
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
    fn of(t: Types, call: Node.Index) ?Min {
        var buffer: [2]Node.Index = undefined;
        var args: Args = .{};
        for (t.tree.builtinCallParams(&buffer, call).?) |param| {
            if (!args.add(t, param)) return null;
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
        fn add(a: *Args, t: Types, param: Node.Index) bool {
            switch (constant(t, param, true, 0)) {
                .value => |value| a.bound = @min(a.bound orelse value, value),
                .other => return false,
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

    /// Where the arithmetic around `start`, the call or a use of a local
    /// that has its type, first passes that type, through parentheses and
    /// `+`, `*` or `<<` by a constant, and the least value of the call
    /// from which it does.
    fn overflow(m: Min, t: Types, start: Node.Index) ?Past {
        const top = (@as(u64, 1) << @intCast(m.bits())) - 1;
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
            steps[count] = m.step(t, parent, child) orelse return null;
            count += 1;
            if (apply(steps[0..count], m.largest) > top) {
                return .{ .node = parent, .from = first(steps[0..count], m.largest, top), .shifted = steps[count - 1].tag == .shl };
            }
        }
        return null;
    }

    /// `parent`, around `child`, as a step of the arithmetic on the call:
    /// `+`, `*` or `<<` by a constant the call's type can hold, the call's
    /// side shifted. Null for anything else.
    fn step(m: Min, t: Types, parent: Node.Index, child: Node.Index) ?Step {
        const tree = t.tree;
        const tag = tree.nodeTag(parent);
        if (tag != .add and tag != .mul and tag != .shl) return null;
        const lhs, const rhs = tree.nodeData(parent).node_and_node;
        // `k << @min(...)` shifts the constant, a comptime_int.
        if (tag == .shl and lhs != child) return null;
        const k = switch (constant(t, if (lhs == child) rhs else lhs, false, 0)) {
            .value => |value| value,
            else => return null,
        };
        // Past the type, Zig rejects the constant for an integer.
        if (k > (@as(u64, 1) << @intCast(m.bits())) - 1 or (tag == .shl and k >= m.bits())) return null;
        return .{ .tag = tag, .k = k };
    }
};

const Step = struct { tag: Node.Tag, k: u64 };

/// Where `Min.overflow` found the arithmetic past the type.
const Past = struct {
    node: Node.Index,
    /// The least value of the call from which it is past.
    from: u64,
    /// Whether the last step is a shift, which drops bits rather than
    /// overflowing.
    shifted: bool,
};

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
    /// A float, a negative number or one past 64 bits.
    other,
};

/// `node` as a constant: a number literal, or a name the function or a
/// container around it declares `const` with one, typed (only when
/// `typed`, and only as an unsigned integer) or not.
fn constant(t: Types, node: Node.Index, typed: bool, depth: u8) Constant {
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
            const decl = constDecl(t, n) orelse return .none;
            if (decl.ast.type_node.unwrap()) |type_node| {
                if (!typed) return .none;
                if (ints.signOfType(tree, type_node) != .unsigned) return .none;
            }
            return constant(t, decl.ast.init_node.unwrap() orelse return .none, typed, depth + 1);
        },
        // Typed `usize`, so a bound alone: as an operand it widens.
        .field_access => return if (typed) arrayLen(t, n, depth) else .none,
        else => return .none,
    }
}

/// `x.len` as a constant when `x` is an array, or a pointer to one, of a
/// type the file writes (`buf` of `var buf: [256]u64`, a parameter
/// `p: *const [256]u8`, a field `buf: [N]u8`): its length, known at
/// comptime though typed `usize`, so `@min(n, buf.len)` narrows as
/// `@min(n, 256)` does (#364). A sentinel is not counted. A slice's is
/// not a constant.
fn arrayLen(t: Types, node: Node.Index, depth: u8) Constant {
    const tree = t.tree;
    const object, const field = tree.nodeData(node).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(field), "len")) return .none;
    const declared = ints.unparen(tree, ints.declaredType(t, object, 0) orelse return .none);
    const array = tree.fullArrayType(types.pointee(tree, declared) orelse declared) orelse return .none;
    return constant(t, array.ast.elem_count, true, depth + 1);
}

/// The `const` declaration of the name `use`: a local before it in a block
/// around it, or a member of a container around it.
fn constDecl(t: Types, use: Node.Index) ?Ast.full.VarDecl {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var child = use;
    var up = t.parents[@backingInt(use)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        switch (tree.nodeTag(parent)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                var buffer: [2]Node.Index = undefined;
                for (tree.blockStatements(&buffer, parent).?) |statement| {
                    if (statement == child) break;
                    const decl = tree.fullVarDecl(statement) orelse continue;
                    if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
                    return if (tree.tokenTag(decl.ast.mut_token) == .keyword_const) decl else null;
                }
            },
            .fn_decl, .test_decl => break,
            else => {},
        }
    }
    var around = t.enclosingContainer(use);
    while (around) |container| : (around = t.enclosingContainer(container)) {
        const decl = tree.fullVarDecl(types.memberDecl(tree, container, name) orelse continue).?;
        return if (tree.tokenTag(decl.ast.mut_token) == .keyword_const) decl else null;
    }
    return null;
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
    try check(arena_state.allocator(), &tree, &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const c = finding.detail.capped;
        try out.writer.print("{d}:{d} {s} (u{d} of {d}, past from {d}{s})\n", .{ loc.line + 1, loc.column + 1, c.expression, c.bits, c.largest, c.from, if (c.shifted) ", shifted" else "" });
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
    ,
        \\6:21 chunks * 32 (u8 of 173, past from 8)
        \\11:58 (c + 1) * 2 (u4 of 11, past from 7)
        \\12:61 c << 2 (u7 of 100, past from 32, shifted)
        \\13:78 2 * c (u4 of 11, past from 8)
        \\14:83 k * c (u3 of 7, past from 4)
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
