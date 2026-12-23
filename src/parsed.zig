//! Rule thirty-two, parsed: a full-width signed `parseInt` result in a
//! plain `-` or `+` with nothing bounding it first.
//!
//!     const at = std.fmt.parseInt(i64, timestamp, 10) catch return false;
//!     return @abs(now_s - at) <= tolerance_s;
//!
//! `at` is any value the text holds. For `x - p`, one of `p` at the type's
//! minimum and `p` at its maximum overflows for every `x` but -1, and for
//! `x + p` for every `x` but 0: so whoever writes the text picks an operand
//! that panics in Debug and ReleaseSafe and wraps unseen in ReleaseFast,
//! wherever `x` came from. When the text is a header, a query parameter or
//! a file, that is a remote panic, and a webhook's freshness check that
//! runs before its signature is checked had it.
//!
//! What is reported is `a - b` or `a + b`, with a plain operator, where
//! one operand is the result of a call named `parseInt` whose type is
//! `i64`, `isize` or `i128`: the call itself, under `try` or `catch`, or a
//! local it initializes. The other operand's type has to be no wider, by
//! what the syntax shows. Nothing may be assigned to the local between,
//! and the function may not compare it (`<`, `<=`, `>`, `>=`), hand it to
//! `@min`, `@max` or a `clamp`, or `switch` on it, before the arithmetic:
//! any of those bounds it at one end at least, and a timestamp no less
//! than zero can be taken from another.
//!
//! Not reported: a narrower type (`parseInt(i32, ...)`), whose sum with an
//! `i64` cannot overflow, or an unsigned one, which a later comparison
//! often checks; text of a fixed width under nineteen characters
//! (`text[0..4]`, a year, or `text[i .. i + 4]`), or whose `.len` the
//! function has held under that (`if (text.len > 10) return error.Long;`,
//! #501), which cannot spell a value near either end;
//! `-|`, `+|`, `-%`, `+%` and `std.math.sub`, which say what happens; and
//! a parsed value that reaches the arithmetic through a field or another
//! function. A product is not read: `secs * 1000` overflows for more
//! values than a sum does, and the corpus has one, in a tool that reads
//! its own data.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const paths = @import("paths.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const ints = @import("ints.zig");
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const wrap = @import("wrap.zig");

/// Appends a finding for every plain sum or difference with an unbounded
/// full-width `parseInt` result as an operand. Everything is allocated
/// with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var lengths: Lengths = .{ .arena = arena, .t = t };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const tag = tree.nodeTag(node);
        if (tag != .sub and tag != .add) continue;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        const value = try unbounded(&lengths, node, lhs, rhs) orelse try unbounded(&lengths, node, rhs, lhs) orelse continue;
        const operator = tree.tokenSlice(tree.nodeMainToken(node));
        const operand = tree.getNodeSource(value.operand);
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = try arena.print("compare `{s}` against bounds first, parse a narrower type and widen it, or say what happens with `{s}|`, `{s}%` or `std.math.{s}`", .{
                operand, operator, operator, if (tag == .sub) "sub" else "add",
            }),
            .detail = .{ .parsed = .{
                .expression = tree.getNodeSource(node),
                .operand = operand,
                .type = tree.getNodeSource(value.type),
            } },
        });
    }
}

/// `side`, an operand of the sum or difference `node`, as a full-width
/// `parseInt` result nothing bounds before it: null when it is none, when
/// `other`, the other operand, is wider, or when the local that holds it
/// is assigned or bounded between the parse and `node`.
fn unbounded(lengths: *Lengths, node: Node.Index, side: Node.Index, other: Node.Index) Allocator.Error!?Parsed {
    const t = lengths.t;
    const tree = t.tree;
    const value = parsedAt(t, ints.unparen(tree, side)) orelse return null;
    if (widerThan(t, other, value.bits)) return null;
    if (try lengths.short(value.call, value.text)) return null;
    const local = value.local orelse return value;
    const function = t.enclosingFn(node) orelse return null;
    if (wrap.changedBetween(t, function, value.call, node, local, null)) return null;
    if (boundedBefore(tree, tree.tokenSlice(tree.nodeMainToken(local)), tree.lastToken(value.call), tree.firstToken(node))) return null;
    return value;
}

const Parsed = struct {
    /// The operand, as it stands in the arithmetic.
    operand: Node.Index,
    /// The `parseInt(T, ...)` call.
    call: Node.Index,
    /// Its `T`.
    type: Node.Index,
    /// The text it reads.
    text: Node.Index,
    /// How many bits `T` has; 64 for `isize`.
    bits: u16,
    /// The local the call initializes, as named in the arithmetic; null
    /// for a call written there.
    local: ?Node.Index,
};

/// `operand` as a full-width signed `parseInt` result: the call, under a
/// `try` or a `catch`, or a local whose initializer that is.
fn parsedAt(t: Types, operand: Node.Index) ?Parsed {
    const tree = t.tree;
    const local: ?Node.Index = if (tree.nodeTag(operand) == .identifier) operand else null;
    const made = if (local) |name| ints.unparen(tree, t.localInit(name) orelse return null) else operand;
    const call = ints.unparen(tree, switch (tree.nodeTag(made)) {
        .@"try" => tree.nodeData(made).node,
        .@"catch" => tree.nodeData(made).node_and_node[0],
        else => made,
    });
    var buffer: [1]Node.Index = undefined;
    const full = tree.fullCall(&buffer, call) orelse return null;
    const name = switch (tree.nodeTag(full.ast.fn_expr)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(full.ast.fn_expr)),
        .field_access => tree.tokenSlice(tree.nodeData(full.ast.fn_expr).node_and_token[1]),
        else => return null,
    };
    if (!std.mem.eql(u8, name, "parseInt") or full.ast.params.len < 2) return null;
    const bits = fullWidth(tree, full.ast.params[0]) orelse return null;
    return .{ .operand = operand, .call = call, .type = full.ast.params[0], .text = full.ast.params[1], .bits = bits, .local = local };
}

/// How many characters spell a value near either end of an `i64`, whose
/// minimum is nineteen digits and a sign.
const long = 19;

/// The comparisons of the file that say some text is too short to spell
/// such a value, gathered at the first question.
const Lengths = struct {
    arena: Allocator,
    t: Types,
    held: ?[]const Held = null,

    /// A comparison, the text it says it of, and whether it says so where
    /// it is true (`text.len < 10`) or where it is false (`text.len > 10`).
    const Held = struct { comparison: Node.Index, text: Node.Index, when: bool };

    /// Whether `text`, what `call` parses, is too short to spell a value
    /// near either end of its type: a slice of a fixed width
    /// (`text[0..4]`, `text[i .. i + 4]`), or one whose `.len` the function
    /// has held under so many before the call (#501).
    fn short(l: *Lengths, call: Node.Index, text: Node.Index) Allocator.Error!bool {
        const t = l.t;
        const tree = t.tree;
        const n = ints.unparen(tree, text);
        if (tree.fullSlice(n)) |slice| return (syntax.width(tree, slice) orelse return false) < long;
        if (!syntax.isPlace(tree, n)) return false;
        const function = t.enclosingFn(call) orelse return false;
        if (l.held == null) l.held = try l.gather();
        // The nearest first: what changes the text after it is after the
        // ones before it, too.
        var at = l.held.?.len;
        while (at > 0) {
            at -= 1;
            const held = l.held.?[at];
            const token = tree.nodeMainToken(held.comparison);
            // The rest are of other functions.
            if (token < tree.firstToken(function)) break;
            if (token >= tree.firstToken(call) or !syntax.sameTokens(tree, held.text, n)) continue;
            if (!holdsAt(t, held.comparison, held.when, call)) continue;
            return !wrap.changedBetween(t, function, held.comparison, call, n, null);
        }
        return false;
    }

    fn gather(l: *Lengths) Allocator.Error![]const Held {
        var all: std.ArrayList(Held) = .empty;
        var nodes = l.t.within(.root, .everything);
        while (nodes.next()) |node| if (heldBy(l.t, node)) |held| try all.append(l.arena, held);
        std.mem.sortUnstable(Held, all.items, l.t.tree, before);
        return all.items;
    }

    fn before(tree: *const Ast, a: Held, b: Held) bool {
        return tree.nodeMainToken(a.comparison) < tree.nodeMainToken(b.comparison);
    }

    /// `node` as a comparison of a `.len` with a constant that says it is
    /// under `long`.
    fn heldBy(t: Types, node: Node.Index) ?Held {
        const tree = t.tree;
        const tag = tree.nodeTag(node);
        const when = switch (tag) {
            .less_than, .less_or_equal, .equal_equal => true,
            .greater_than, .greater_or_equal, .bang_equal => false,
            else => return null,
        };
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        const len = ints.unparen(tree, lhs);
        if (tree.nodeTag(len) != .field_access) return null;
        const text, const field = tree.nodeData(len).node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(field), "len")) return null;
        const k = ints.constant(t, rhs, 0) orelse return null;
        const most = if (tag == .less_than or tag == .greater_or_equal) k -| 1 else k;
        return if (most < long) .{ .comparison = node, .text = text, .when = when } else null;
    }
};

/// Whether `node`, further on, runs only where `condition` is `when`: in
/// the branch of an `if` it picks, after one it does not pick that leaves
/// (`if (text.len > 10) return error.Long;`), after an assert of it, or on
/// the right of an `and` or an `or` it is on the left of.
fn holdsAt(t: Types, condition: Node.Index, when: bool, node: Node.Index) bool {
    const tree = t.tree;
    var child = condition;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
        switch (tree.nodeTag(parent)) {
            .grouped_expression => {},
            // All of an `and` is true only where each side is, and all of
            // an `or` false only where each is.
            .bool_and, .bool_or => |tag| {
                if ((tag == .bool_and) != when) return false;
                if (inside(tree, tree.nodeData(parent).node_and_node[1], node)) return true;
            },
            .if_simple, .@"if" => return tree.fullIf(parent).?.ast.cond_expr == child and picksFor(t, parent, when, node),
            .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                return when and syntax.lastNameIs(tree, tree.fullCall(&buffer, parent).?.ast.fn_expr, "assert");
            },
            else => return false,
        }
    }
    return false;
}

/// Whether `node` runs only where the condition of `chosen`, an `if`, is
/// `when`: it is in the branch that picks, or after an `if` whose other
/// branch leaves.
fn picksFor(t: Types, chosen: Node.Index, when: bool, node: Node.Index) bool {
    const full = t.tree.fullIf(chosen).?;
    const then: ?Node.Index = full.ast.then_expr;
    const picked, const other = if (when) .{ then, full.ast.else_expr.unwrap() } else .{ full.ast.else_expr.unwrap(), then };
    if (picked) |branch| if (inside(t.tree, branch, node)) return true;
    const passed = other orelse return false;
    return !inside(t.tree, passed, node) and leaves(t, passed);
}

fn inside(tree: *const Ast, outer: Node.Index, node: Node.Index) bool {
    const at = tree.nodeMainToken(node);
    return at >= tree.firstToken(outer) and at <= tree.lastToken(outer);
}

/// Whether nothing after `branch` runs once it has: it is a `return` and
/// the like (`paths.ends`), or a block whose last statement is.
fn leaves(t: Types, branch: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const statements = t.tree.blockStatements(&buffer, branch) orelse return paths.ends(t, branch);
    return statements.len > 0 and paths.ends(t, statements[statements.len - 1]);
}

/// The bits of `type_expr` when it names a signed integer no narrower than
/// a pointer: `i64` and `i128`, and `isize`, taken as 64.
fn fullWidth(tree: *const Ast, type_expr: Node.Index) ?u16 {
    const bits = intBits(tree, type_expr, 'i') orelse return null;
    return if (bits >= 64) bits else null;
}

/// The bits of the integer type `type_expr` names with the letter `sign`
/// (`i` or `u`): `i64` is 64, and `isize` and `usize` 64 too.
fn intBits(tree: *const Ast, type_expr: Node.Index, sign: u8) ?u16 {
    const n = ints.unparen(tree, type_expr);
    if (tree.nodeTag(n) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(n));
    if (name.len < 2 or name[0] != sign) return null;
    if (std.mem.eql(u8, name[1..], "size")) return 64;
    return std.fmt.parseInt(u16, name[1..], 10) catch null;
}

/// Whether the syntax shows `other`, the arithmetic's other operand, an
/// integer of more than `bits` bits, which the sum is then computed in.
fn widerThan(t: Types, other: Node.Index, bits: u16) bool {
    const declared = ints.declaredType(t, other, 0) orelse return false;
    const width = intBits(t.tree, declared, 'i') orelse intBits(t.tree, declared, 'u') orelse return false;
    return width > bits;
}

/// Whether anything between tokens `after` and `before` bounds the local
/// `name`: an ordering comparison with it as an operand, `@min`, `@max`
/// or a call named `clamp` with it as an argument, or a `switch` on it.
fn boundedBefore(tree: *const Ast, name: []const u8, after: Ast.TokenIndex, before: Ast.TokenIndex) bool {
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const at = tree.nodeMainToken(node);
        if (at <= after or at >= before) continue;
        if (bounds(tree, node, name)) return true;
    }
    return false;
}

/// Whether `node` bounds the local `name`, at one end at least.
fn bounds(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    switch (tree.nodeTag(node)) {
        .less_than, .less_or_equal, .greater_than, .greater_or_equal => {
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            return isName(tree, lhs, name) or isName(tree, rhs, name);
        },
        .@"switch", .switch_comma => return isName(tree, tree.fullSwitch(node).?.ast.condition, name),
        else => {},
    }
    var buffer: [2]Node.Index = undefined;
    const arguments = limited(tree, &buffer, node) orelse return false;
    for (arguments) |argument| if (isName(tree, argument, name)) return true;
    return false;
}

/// The arguments of `node` when it is a call that gives back one of them,
/// or something between them: `@min`, `@max`, or a call named `clamp`.
fn limited(tree: *const Ast, buffer: *[2]Node.Index, node: Node.Index) ?[]const Node.Index {
    if (tree.builtinCallParams(buffer, node)) |params| {
        const builtin = tree.tokenSlice(tree.nodeMainToken(node));
        return if (std.mem.eql(u8, builtin, "@min") or std.mem.eql(u8, builtin, "@max")) params else null;
    }
    const call = tree.fullCall(buffer[0..1], node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]), "clamp")) return null;
    return call.ast.params;
}

fn isName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    const n = ints.unparen(tree, node);
    return tree.nodeTag(n) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), name);
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col expression | operand | type`, in source order.
fn expectParsed(source: [:0]const u8, expected: []const u8) !void {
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
        const p = finding.detail.parsed;
        try out.writer.print("{d}:{d} {s} | {s} | {s}\n", .{ loc.line + 1, loc.column + 1, p.expression, p.operand, p.type });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a full-width parseInt result in a plain - or + before anything bounds it (#235)" {
    try expectParsed(
        \\fn fresh(timestamp: []const u8, now_s: i64) bool { const at = std.fmt.parseInt(i64, timestamp, 10) catch return false; return @abs(now_s - at) <= tolerance_s; }
        \\fn tried(s: []const u8, base: i64) !i64 { const n = try std.fmt.parseInt(i64, s, 10); return base + n; }
        \\fn first(s: []const u8) !isize { const off = try fmt.parseInt(isize, s, 0); return off - 1; }
        \\fn inPlace(s: []const u8, now: i64) !i64 { return now - (try parseInt(i64, s, 10)); }
        \\fn orZero(s: []const u8, now: i128) i128 { const at = std.fmt.parseInt(i128, s, 10) catch 0; return (at) + now; }
        \\fn laterBound(s: []const u8, now: i64) !bool { const at = try std.fmt.parseInt(i64, s, 10); const age = now - at; return at > 0 and age < 300; }
        \\fn longText(text: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, text[0..20], 10); return now - at; }
        \\fn openText(text: []const u8, i: usize, now: i64) !i64 { const at = try std.fmt.parseInt(i64, text[i..], 10); return now - at; }
    ,
        \\1:132 now_s - at | at | i64
        \\2:94 base + n | n | i64
        \\3:84 off - 1 | off | isize
        \\4:51 now - (try parseInt(i64, s, 10)) | try parseInt(i64, s, 10) | i64
        \\5:101 (at) + now | at | i128
        \\6:105 now - at | at | i64
        \\7:110 now - at | at | i64
        \\8:118 now - at | at | i64
        \\
    );
}

test "not reported: bounded first, a narrower or unsigned parse, a wider sum, an operator that says, assigned between (#235)" {
    try expectParsed(
        \\fn compared(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); if (at < now - 300 or at > now + 300) return error.Stale; return now - at; }
        \\fn oneEnd(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); if (0 > at) return error.Negative; return now - at; }
        \\fn asserted(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); std.debug.assert(at >= 0); return now - at; }
        \\fn clamped(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); const c = std.math.clamp(at, 0, now); return now - at + c; }
        \\fn least(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); const m = @max(at, 0); return now - at + m; }
        \\fn switched(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); switch (at) { 0...9 => {}, else => return error.Range } return now - at; }
        \\fn narrower(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i32, s, 10); return now - at; }
        \\fn narrowSum(s: []const u8, base: i32) !i32 { const n = try std.fmt.parseInt(i32, s, 10); return base + n; }
        \\fn unsigned(s: []const u8, now: u64) !u64 { const at = try std.fmt.parseInt(u64, s, 10); return now - at; }
        \\fn generic(comptime T: type, s: []const u8, now: T) !T { const at = try std.fmt.parseInt(T, s, 10); return now - at; }
        \\fn widened(s: []const u8, now: i128) !i128 { const at = try std.fmt.parseInt(i64, s, 10); return now - at; }
        \\fn cast(s: []const u8, now: i64) !i128 { const at = try std.fmt.parseInt(i64, s, 10); return @as(i128, now) - at; }
        \\fn saturating(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); return now -| at; }
        \\fn wrapping(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); return now +% at; }
        \\fn checked(s: []const u8, now: i64) !i64 { const at = try std.fmt.parseInt(i64, s, 10); return std.math.sub(i64, now, at); }
        \\fn reassigned(s: []const u8, now: i64) !i64 { var at = try std.fmt.parseInt(i64, s, 10); at = 0; return now - at; }
        \\fn product(s: []const u8) !i64 { const secs = try std.fmt.parseInt(i64, s, 10); return secs * 1000; }
        \\fn other(s: []const u8, now: i64) !i64 { const at = try parse(i64, s); return now - at; }
        \\fn year(text: []const u8) !i64 { const y = try std.fmt.parseInt(i64, text[0..4], 10); return y - 1; }
        \\fn float(s: []const u8, now: f64) !f64 { const at = try std.fmt.parseFloat(f64, s); return now - at; }
    , "");
}

test "text whose length says nothing of the top, or is asked of elsewhere, may spell any value (#501)" {
    try expectParsed(
        \\fn short(s: []const u8) !i64 { if (s.len < 3) return error.Short; const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn goesOn(s: []const u8) !i64 { if (s.len > 10) log(s); const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn twenty(s: []const u8) !i64 { if (s.len > 20) return error.Long; const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn other(s: []const u8, k: []const u8) !i64 { if (k.len > 10) return error.Long; const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn either(s: []const u8, b: bool) !i64 { if (s.len > 10 and b) return error.Long; const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn moved(s: []const u8, k: []const u8) !i64 { var x = s; if (x.len > 10) return error.Long; x = k; const v = try std.fmt.parseInt(i64, x, 10); return v - 1; }
        \\fn after(s: []const u8) !i64 { const v = try std.fmt.parseInt(i64, s, 10); if (s.len > 10) return error.Long; return v - 1; }
        \\fn wide(s: []const u8, i: usize) !i64 { const v = try std.fmt.parseInt(i64, s[i .. i + 20], 10); return v - 1; }
        \\fn apart(s: []const u8, i: usize, j: usize) !i64 { const v = try std.fmt.parseInt(i64, s[i .. j + 4], 10); return v - 1; }
    ,
        \\1:118 v - 1 | v | i64
        \\2:108 v - 1 | v | i64
        \\3:119 v - 1 | v | i64
        \\4:133 v - 1 | v | i64
        \\5:134 v - 1 | v | i64
        \\6:151 v - 1 | v | i64
        \\7:118 v - 1 | v | i64
        \\8:105 v - 1 | v | i64
        \\9:115 v - 1 | v | i64
        \\
    );
}

test "not reported: text held too short to spell a value near either end (#501)" {
    try expectParsed(
        \\fn long(s: []const u8) !i64 { if (s.len > 10) return error.Long; const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn block(s: []const u8) !i64 { if (s.len >= max) { log(s); return error.Long; } const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn either(s: []const u8) !i64 { if (s.len == 0 or s.len > 10) return error.Bad; const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn inside(s: []const u8) !i64 { if (s.len <= 10) { const v = try std.fmt.parseInt(i64, s, 10); return v - 1; } return 0; }
        \\fn otherwise(s: []const u8) !i64 { if (s.len > 10) return 0 else { const v = try std.fmt.parseInt(i64, s, 10); return v - 1; } }
        \\fn exact(s: []const u8) !i64 { if (s.len != 4) return error.Bad; const v = try std.fmt.parseInt(i64, s, 10); return v - 1; }
        \\fn asserted(f: *F) !i64 { std.debug.assert(f.text.len < 19); const v = try std.fmt.parseInt(i64, f.text, 10); return v - 1; }
        \\fn year(s: []const u8, i: usize) !i64 { const v = try std.fmt.parseInt(i64, s[i .. i + 4], 10); return v - 1; }
        \\fn month(s: []const u8, i: usize) !i64 { const v = try std.fmt.parseInt(i64, s[i + 5 .. i + 7], 10); return v - 1; }
        \\const max = 19;
    , "");
}
