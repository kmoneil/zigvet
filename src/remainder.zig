//! Rule thirty-one, remainder: a remainder taken by hand from a floor
//! division, whose product overflows where `@mod` does not.
//!
//!     return t - @divFloor(t, 86400) * 86400;
//!
//! For a `t` near its type's minimum that is no multiple of the divisor,
//! `@divFloor(t, 86400) * 86400` is below the minimum: a panic in Debug and
//! ReleaseSafe, undefined behavior in ReleaseFast. `@mod(t, 86400)` is the
//! same value everywhere else and cannot overflow. Calendar code does this
//! to split a timestamp into days and a time of day, and the timestamp is
//! often parsed from input, so the minimum is one request away.
//!
//! What is reported is `a - q * d` or `a - d * q`, with plain `-` and `*`,
//! where `q` is `@divFloor(a, d)`, written in place or as a local's
//! initializer (`const days = @divFloor(us, per_day);`), and `a` and `d`
//! are the same tokens in both. `a` has to be what the function is handed,
//! a signed integer by what the syntax shows of its type (`ints`): a
//! parameter, a place reached from one (`s.at`, `at.*`), or a `const` local
//! that is a copy or a sum of such (`const local = p.sec + p.offset;`,
//! #520), with nothing assigned to it or to the quotient's local, nor
//! either's address taken, between the division and the subtraction.
//!
//! What it is handed, the function cannot bound: its caller picks it. What
//! it computed has the computation's range, which the syntax does not show.
//! Of the seventeen hand-written remainders in the corpus, thirteen are of
//! such a local, bounded by what made it: the `z` and `y` of Howard
//! Hinnant's date algorithms, from a day count that is itself a quotient or
//! a year that depends on the month, a reading of the wall clock, and pixel
//! offsets. Those are not reported.
//!
//! The other four are a `z` made from a day count that is a parameter, and
//! cannot overflow either: `days + 719468` is above the least multiple of
//! 146097 in an i64 whatever `days` is. So `a` has to come near enough to
//! its type's minimum, too (`Range`): not when that much is added to it, not
//! when the function holds it up from there (`if (t < 0) return null;`), and
//! not when the divisor is a power of two, which divides the minimum.
//!
//! Also not reported: a product made in a wider type, where the quotient's
//! local or the divisor is declared one (`const days: i64 = @divFloor(secs,
//! 86400);` of a `secs: i32`, #500); `@divTrunc`, whose product is never further from
//! zero than `a` and so cannot overflow; an unsigned `a`, a float, or one
//! whose type the file does not show; `-%` and `*%`, which say what
//! happens; and anything outside a function, which is evaluated at compile
//! time.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const ints = @import("ints.zig");
const paths = @import("paths.zig");
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const wrap = @import("wrap.zig");

/// Appends a finding for every remainder taken by hand from a floor
/// division of a signed integer. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var tests: Tests = .{ .arena = arena, .t = t };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .sub) continue;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        const product = ints.unparen(tree, rhs);
        if (tree.nodeTag(product) != .mul) continue;
        const a = ints.unparen(tree, lhs);
        const x, const y = tree.nodeData(product).node_and_node;
        const quotient = quotientOf(t, x, y, a) orelse quotientOf(t, y, x, a) orelse continue;
        const function = t.enclosingFn(node) orelse continue;
        const ranges: Ranges = .{ .t = t, .tests = &tests, .function = function, .at = node };
        const range = try ranges.of(a, 0) orelse continue;
        if (!fallsBelow(t, range, quotient.divisor) or widened(t, quotient, range.type)) continue;
        if (wrap.changedBetween(t, function, quotient.call, node, a, quotient.local)) continue;
        if (wrap.calledBetween(t, function, quotient.call, tree.firstToken(quotient.call), node, a)) continue;
        const dividend = tree.getNodeSource(a);
        const divisor = tree.getNodeSource(quotient.divisor);
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = try arena.print("write `@mod({s}, {s})`, the same value wherever this one does not overflow", .{ dividend, divisor }),
            .detail = .{ .remainder = .{ .expression = tree.getNodeSource(node), .dividend = dividend, .divisor = divisor } },
        });
    }
}

/// How near the two ends of its type a signed integer can come, by what
/// the file shows of it.
const Range = struct {
    type: Node.Index,
    /// How far above the type's minimum the least it can be is. Null when
    /// it stays well above that.
    low: ?u64 = 0,
    /// How far below the type's maximum the most it can be is, or null.
    high: ?u64 = 0,

    /// What `0 - x` is, of an `x` of this range.
    fn negated(r: Range) Range {
        return .{
            .type = r.type,
            .low = if (r.high) |high| high +| 1 else null,
            .high = if (r.low) |low| low -| 1 else null,
        };
    }

    /// What `x + n` is, or `x - n` where it `falls`.
    fn moved(r: Range, n: u64, falls: bool) Range {
        const up: u64, const down: u64 = if (falls) .{ 0, n } else .{ n, 0 };
        return .{
            .type = r.type,
            .low = if (r.low) |low| (low +| up) -| down else null,
            .high = if (r.high) |high| (high +| down) -| up else null,
        };
    }

    /// What `x + y` is, with `y` of the range `other`. Each comes as near
    /// an end as it does alone, with the other at zero, but for one of a
    /// narrower type. Null where the file does not show which type is the
    /// wider, which is the sum's.
    fn plus(r: Range, tree: *const Ast, other: Range) ?Range {
        const fits = ints.noWider(tree, other.type, r.type);
        const holds = ints.noWider(tree, r.type, other.type);
        if (fits and holds) return .{ .type = r.type, .low = nearest(r.low, other.low), .high = nearest(r.high, other.high) };
        return if (fits) r else if (holds) other else null;
    }

    fn nearest(a: ?u64, b: ?u64) ?u64 {
        return @min(a orelse return b, b orelse return a);
    }

    /// What it is after a `+%` or `-%`, which turns past either end to the
    /// other.
    fn wrapped(r: Range) Range {
        return if (r.low == null and r.high == null) r else .{ .type = r.type };
    }
};

/// Whether the multiple of `divisor` below a value of `range` can be below
/// its type's minimum. The minimum of an `i64` is a multiple of every power
/// of two, and 55808 below the next multiple of 86400: from there up,
/// nothing overflows. A divisor the file does not show the value of is
/// taken to be no such number.
fn fallsBelow(t: Types, range: Range, divisor: Node.Index) bool {
    const low = range.low orelse return false;
    const d = ints.constant(t, divisor, 0) orelse return low == 0;
    if (d == 0) return false;
    const bits = ints.signedBits(t.tree, range.type) orelse 0;
    if (bits == 0 or bits > 128) return low == 0 and !std.math.isPowerOfTwo(d);
    return low < (@as(u128, 1) << @intCast(bits - 1)) % d;
}

/// What a remainder's dividend is made of, read for its range.
const Ranges = struct {
    t: Types,
    tests: *Tests,
    function: Node.Index,
    /// The subtraction, where the range is asked for.
    at: Node.Index,

    /// The range of `node` when it is a signed integer the function is
    /// handed, a parameter or a place reached from one, or made from such
    /// alone: a `const` local that is one, or a sum or difference of them
    /// and of integers written out. Null for any other: what the function
    /// computed, whose range is the computation's.
    fn of(r: Ranges, node: Node.Index, depth: u8) Allocator.Error!?Range {
        const tree = r.t.tree;
        if (depth > deepest) return null;
        const n = ints.unparen(tree, node);
        switch (tree.nodeTag(n)) {
            .add, .sub, .add_wrap, .sub_wrap => return r.ofSum(n, depth),
            else => {},
        }
        const range = try r.ofPlace(n, depth) orelse return null;
        return try r.tests.bounded(range, r.function, n, r.at);
    }

    fn ofPlace(r: Ranges, place: Node.Index, depth: u8) Allocator.Error!?Range {
        const t = r.t;
        const tree = t.tree;
        if (isParameter(tree, r.function, wrap.rootName(tree, place) orelse return null)) {
            const declared = ints.declaredType(t, place, 0) orelse return null;
            return if (ints.isSignedInt(tree, declared)) .{ .type = declared } else null;
        }
        if (tree.nodeTag(place) != .identifier) return null;
        const made = try r.of(t.localConst(place) orelse return null, depth + 1) orelse return null;
        // One declared wider holds no more than what it is given.
        if (t.bindingType(place, 0)) |declared| if (!ints.noWider(tree, declared, made.type)) return null;
        return made;
    }

    /// The range of `x + y` or `x - y`, where one of them may be an integer
    /// written out, or a `const` given one.
    fn ofSum(r: Ranges, node: Node.Index, depth: u8) Allocator.Error!?Range {
        const tree = r.t.tree;
        const tag = tree.nodeTag(node);
        const takes = tag == .sub or tag == .sub_wrap;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        const sum = if (ints.constant(r.t, rhs, 0)) |n|
            (try r.of(lhs, depth + 1) orelse return null).moved(n, takes)
        else sum: {
            const right = try r.of(rhs, depth + 1) orelse return null;
            const added = if (takes) right.negated() else right;
            if (ints.constant(r.t, lhs, 0)) |n| break :sum added.moved(n, false);
            const left = try r.of(lhs, depth + 1) orelse return null;
            break :sum left.plus(tree, added) orelse return null;
        };
        return if (tag == .add or tag == .sub) sum else sum.wrapped();
    }
};

/// How far a dividend is followed through locals and sums.
const deepest = 6;

/// What each function of the file compares with something that is the same
/// whatever it is handed (`t < 0`, `t > limits.last`), gathered at the
/// first question.
const Tests = struct {
    arena: Allocator,
    t: Types,
    /// By the function they are in, in source order.
    all: ?std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Test)) = null,

    /// A comparison, with the place it is of on its left.
    const Test = struct { node: Node.Index, rel: syntax.Rel, place: Node.Index };

    /// The comparisons before a remainder that are looked at. After more of
    /// them, every end is taken to be held.
    const most = 64;

    /// `range`, the one of `place`, without an end that `function` holds it
    /// away from at `at` by a comparison (`if (t < 0) return null;`).
    fn bounded(all: *Tests, range: Range, function: Node.Index, place: Node.Index, at: Node.Index) Allocator.Error!Range {
        const t = all.t;
        const tree = t.tree;
        if (all.all == null) all.all = try all.gather();
        const tests = all.all.?.get(function) orelse return range;
        const held: Range = .{ .type = range.type, .low = null, .high = null };
        var rest = range;
        for (tests.items, 0..) |one, asked| {
            if (tree.nodeMainToken(one.node) >= tree.firstToken(at)) break;
            if (asked == most) return held;
            if (!syntax.sameTokens(tree, one.place, place)) continue;
            for ([_]bool{ true, false }) |when| {
                if (!paths.holdsAt(t, one.node, when, at)) continue;
                switch (if (when) one.rel else one.rel.negate()) {
                    .gt, .ge => rest.low = null,
                    .lt, .le => rest.high = null,
                    .eq => return held,
                    .ne => {},
                }
            }
        }
        return rest;
    }

    fn gather(all: *Tests) Allocator.Error!std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Test)) {
        const t = all.t;
        const tree = t.tree;
        var found: std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Test)) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const rel = syntax.Rel.of(tree.nodeTag(node)) orelse continue;
            const function = t.enclosingFn(node) orelse continue;
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            const place, const turned = if (isFixed(t, function, rhs, 0)) .{ lhs, rel } else if (isFixed(t, function, lhs, 0)) .{ rhs, rel.flip() } else continue;
            const of = try found.getOrPutValue(all.arena, function, .empty);
            try of.value_ptr.append(all.arena, .{ .node = node, .rel = turned, .place = ints.unparen(tree, place) });
        }
        return found;
    }

    /// Whether `node` is the same whatever `function` is handed: a number,
    /// a name that is none of its parameters, or a `const` of its own given
    /// such, what is reached from one (`limits.last`), a call of one
    /// (`minInt(i64)`), or arithmetic on these.
    fn isFixed(t: Types, function: Node.Index, node: Node.Index, depth: u8) bool {
        const tree = t.tree;
        if (depth > deepest) return false;
        const n = ints.unparen(tree, node);
        switch (tree.nodeTag(n)) {
            .number_literal, .char_literal => return true,
            .negation => return isFixed(t, function, tree.nodeData(n).node, depth + 1),
            .field_access => return isFixed(t, function, tree.nodeData(n).node_and_token[0], depth + 1),
            .add, .sub, .mul, .shl => {
                const lhs, const rhs = tree.nodeData(n).node_and_node;
                return isFixed(t, function, lhs, depth + 1) and isFixed(t, function, rhs, depth + 1);
            },
            .identifier => {
                if (t.isLocal(n)) return isFixed(t, function, t.localConst(n) orelse return false, depth + 1);
                return !isParameter(tree, function, tree.tokenSlice(tree.nodeMainToken(n)));
            },
            .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, n).?;
                for (call.ast.params) |param| if (!isFixed(t, function, param, depth + 1)) return false;
                return isFixed(t, function, call.ast.fn_expr, depth + 1);
            },
            else => return false,
        }
    }
};

/// Whether the product is made in a type wider than `declared`, the
/// dividend's, where it does not overflow (#500): the quotient's local is
/// declared one (`const days: i64 = @divFloor(secs, 86400);`), or the
/// divisor is.
fn widened(t: Types, quotient: Quotient, declared: Node.Index) bool {
    if (quotient.local) |local| {
        if (t.bindingType(local, 0)) |type_expr| if (!ints.noWider(t.tree, type_expr, declared)) return true;
    }
    const divisor = ints.declaredType(t, quotient.divisor, 0) orelse return false;
    return !ints.noWider(t.tree, divisor, declared);
}

const Quotient = struct {
    /// The `@divFloor(a, d)`.
    call: Node.Index,
    /// The `d` of it.
    divisor: Node.Index,
    /// The local it initializes, as named in the product; null for a
    /// division written there.
    local: ?Node.Index,
};

/// `q` as the floor division of `a` by `d`: `@divFloor(a, d)` itself, or a
/// local whose initializer it is, with `a` and `d` the same tokens as its
/// operands.
fn quotientOf(t: Types, q: Node.Index, d: Node.Index, a: Node.Index) ?Quotient {
    const tree = t.tree;
    const n = ints.unparen(tree, q);
    const call, const local: ?Node.Index = switch (tree.nodeTag(n)) {
        .builtin_call_two, .builtin_call_two_comma => .{ n, null },
        .identifier => .{ ints.unparen(tree, t.localInit(n) orelse return null), n },
        else => return null,
    };
    var buffer: [2]Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, call) orelse return null;
    if (params.len != 2 or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(call)), "@divFloor")) return null;
    if (!syntax.sameTokens(tree, ints.unparen(tree, params[0]), a)) return null;
    if (!syntax.sameTokens(tree, ints.unparen(tree, params[1]), ints.unparen(tree, d))) return null;
    return .{ .call = call, .divisor = params[1], .local = local };
}

/// Whether `name` is a parameter of `function`.
fn isParameter(tree: *const Ast, function: Node.Index, name: []const u8) bool {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(function).node_and_node[0]).?;
    var params = proto.iterate(tree);
    while (params.next()) |param| {
        if (std.mem.eql(u8, tree.tokenSlice(param.name_token orelse continue), name)) return true;
    }
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col expression | dividend | divisor`, in source order.
fn expectRemainders(source: [:0]const u8, expected: []const u8) !void {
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
        const r = finding.detail.remainder;
        try out.writer.print("{d}:{d} {s} | {s} | {s}\n", .{ loc.line + 1, loc.column + 1, r.expression, r.dividend, r.divisor });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a remainder by hand from a floor division (#239)" {
    try expectRemainders(
        \\fn secondsOfDay(t: i64) i64 { return t - @divFloor(t, 86400) * 86400; }
        \\fn flipped(t: i64) i64 { return t - 86400 * @divFloor(t, 86400); }
        \\fn split(us: i64) u64 { const days = @divFloor(us, std.time.us_per_day); const rest: u64 = @intCast(us - days * std.time.us_per_day); return rest; }
        \\fn grouped(t: isize, d: isize) isize { return (t) - (@divFloor(t, d) * (d)); }
        \\fn field(s: *const Stamp) i64 { return s.at - @divFloor(s.at, day) * day; }
        \\fn pointed(at: *const i32) i32 { const q = @divFloor(at.*, 7); return at.* - q * 7; }
        \\const Stamp = struct { at: i64 };
    ,
        \\1:38 t - @divFloor(t, 86400) * 86400 | t | 86400
        \\2:33 t - 86400 * @divFloor(t, 86400) | t | 86400
        \\3:101 us - days * std.time.us_per_day | us | std.time.us_per_day
        \\4:47 (t) - (@divFloor(t, d) * (d)) | t | d
        \\5:40 s.at - @divFloor(s.at, day) * day | s.at | day
        \\6:71 at.* - q * 7 | at.* | 7
        \\
    );
}

test "not a remainder that overflows: truncated, unsigned, a float, unknown, a local, wrapping, another operand, changed between" {
    try expectRemainders(
        \\fn truncated(t: i64) i64 { return t - @divTrunc(t, 86400) * 86400; }
        \\fn unsigned(t: u64) u64 { return t - @divFloor(t, 86400) * 86400; }
        \\fn float(x: f64) f64 { return x - @divFloor(x, 360.0) * 360.0; }
        \\fn unknown(t: T) T { return t - @divFloor(t, 86400) * 86400; }
        \\fn wrappingSub(t: i64) i64 { return t -% @divFloor(t, 86400) * 86400; }
        \\fn wrappingMul(t: i64) i64 { return t - @divFloor(t, 86400) *% 86400; }
        \\fn otherDivisor(t: i64) i64 { return t - @divFloor(t, 86400) * 3600; }
        \\fn otherDividend(t: i64, u: i64) i64 { return u - @divFloor(t, 86400) * 86400; }
        \\fn sum(t: i64) i64 { return t + @divFloor(t, 86400) * 86400; }
        \\fn moved(s: *Stamp) i64 { const days = @divFloor(s.at, 86400); s.at += 1; return s.at - days * 86400; }
        \\fn reassigned(t: i64) i64 { var days = @divFloor(t, 86400); days = 0; return t - days * 86400; }
        \\fn widened(year: i32) u64 { const y: i64 = @as(i64, year) - 1; const era: i64 = @divFloor(y, 400); return @intCast(y - era * 400); }
        \\fn ofQuotient(us: i64) u64 { const z: i64 = @divFloor(us, per_day) + 719468; const era = @divFloor(z, 146097); return @intCast(z - era * 146097); }
        \\fn global() i64 { return epoch - @divFloor(epoch, 86400) * 86400; }
        \\const Stamp = struct { at: i64 };
        \\var epoch: i64 = 0;
        \\fn call(c: *Clock) i64 { return c.now() - @divFloor(c.now(), 86400) * 86400; }
        \\const at_comptime: i64 = big - @divFloor(big, 86400) * 86400;
        \\const big: i64 = 1 << 40;
    , "");
}

test "a local that is a copy or a sum of what the function is handed (#520)" {
    try expectRemainders(
        \\const Parts = struct { sec: i64, offset: i32 };
        \\fn sum(p: Parts) i64 { const local = p.sec + p.offset; const days = @divFloor(local, 86400); return local - days * 86400; }
        \\fn copied(p: *const Parts) i64 { const sec = p.sec; return sec - @divFloor(sec, 86400) * 86400; }
        \\fn again(t: i64) i64 { const a = t; const b: i64 = (a - 1); return b - @divFloor(b, 86400) * 86400; }
        \\fn taken(p: Parts) i64 { const u = p.offset - p.sec; return u - @divFloor(u, 86400) * 86400; }
        \\fn little(t: i64) i64 { const u = hour + t; return u - @divFloor(u, 86400) * 86400; }
        \\fn turned(t: i64) i64 { const u = t +% 719468; return u - @divFloor(u, 146097) * 146097; }
        \\fn lowest(a: i64, b: i64) i64 { const u = a + (b + 719468); return u - @divFloor(u, 146097) * 146097; }
        \\const hour = 3600;
    ,
        \\2:101 local - days * 86400 | local | 86400
        \\3:60 sec - @divFloor(sec, 86400) * 86400 | sec | 86400
        \\4:68 b - @divFloor(b, 86400) * 86400 | b | 86400
        \\5:61 u - @divFloor(u, 86400) * 86400 | u | 86400
        \\6:52 u - @divFloor(u, 86400) * 86400 | u | 86400
        \\7:55 u - @divFloor(u, 146097) * 146097 | u | 146097
        \\8:68 u - @divFloor(u, 146097) * 146097 | u | 146097
        \\
    );
}

test "not a local that comes near the minimum: a wider one, one with enough added, one the function computed (#520)" {
    try expectRemainders(
        \\const Parts = struct { sec: i64, offset: i32, size: isize, count: u32, at: Stamp };
        \\fn wider(year: i32) i64 { const y: i64 = year; return y - @divFloor(y, 400) * 400; }
        \\fn widerSum(year: i32) i64 { const y: i64 = year - 1; return y - @divFloor(y, 400) * 400; }
        \\fn widerFirst(year: i32) i64 { const w: i64 = year; const y = w - 1; return y - @divFloor(y, 400) * 400; }
        \\fn dayOfEra(days: i64) i64 { const z = days + 719468; const era = @divFloor(z, 146097); return z - era * 146097; }
        \\fn enough(t: i64) i64 { const u = t + 60000; return u - @divFloor(u, 86400) * 86400; }
        \\fn unshownDivisor(t: i64) i64 { const u = t + 719468; return u - @divFloor(u, time.s_per_day) * time.s_per_day; }
        \\fn unshownWidth(t: isize) isize { const u = t + 719468; return u - @divFloor(u, 146097) * 146097; }
        \\fn unshownOffset(t: i64) i64 { const u = t + time.s_per_hour; return u - @divFloor(u, 86400) * 86400; }
        \\fn unshownWider(p: Parts) i64 { const u = p.sec + p.size; return u - @divFloor(u, 86400) * 86400; }
        \\fn unshownType(p: Parts) i64 { const u = p.sec + p.at; return u - @divFloor(u, 86400) * 86400; }
        \\fn unsigned(p: Parts) i64 { const u = p.sec + p.count; return u - @divFloor(u, 86400) * 86400; }
        \\fn variable(t: i64) i64 { var u = t; u = @max(u, 0); return u - @divFloor(u, 86400) * 86400; }
        \\fn quotient(t: i64) i64 { const u = @divFloor(t, 1000); return u - @divFloor(u, 86400) * 86400; }
        \\fn chosen(t: i64) i64 { const u = if (t < 0) 0 else t; return u - @divFloor(u, 86400) * 86400; }
        \\fn itself() i64 { const u = u; return u - @divFloor(u, 86400) * 86400; }
    , "");
}

test "not one the function holds up from the minimum" {
    try expectRemainders(
        \\const Parts = struct { sec: i64, offset: i32 };
        \\fn before(t: i64) ?i64 { if (t < 0) return null; return t - @divFloor(t, 86400) * 86400; }
        \\fn around(t: i64) i64 { if (0 <= t) { const days = @divFloor(t, 86400); return t - days * 86400; } return 0; }
        \\fn asserted(t: i64) i64 { assert(t > -1000); return t - @divFloor(t, 86400) * 86400; }
        \\fn between(t: i64) ?i64 { if (t < std.math.minInt(i64) + 86400 or t > limits.last) return null; return t - @divFloor(t, 86400) * 86400; }
        \\fn equal(t: i64) i64 { if (t == 90000) return t - @divFloor(t, 86400) * 86400; return 0; }
        \\fn ofIts(t: i64) ?i64 { const first = -62135596800; if (t < first) return null; return t - @divFloor(t, 86400) * 86400; }
        \\fn sum(p: Parts) ?i64 { const u = p.sec + p.offset; if (u < 0) return null; return u - @divFloor(u, 86400) * 86400; }
        \\fn part(p: Parts) ?i64 { if (p.sec < 0) return null; const u = p.sec + p.offset; return u - @divFloor(u, 86400) * 86400; }
        \\fn taken(p: Parts) ?i64 { if (p.sec > 1 << 40) return null; const u = p.offset - p.sec; return u - @divFloor(u, 86400) * 86400; }
        \\fn turned(t: i64) ?i64 { if (t < 0 or t > 9) return null; const u = t +% 1; return u - @divFloor(u, 86400) * 86400; }
    , "");
}

test "held at the other end, by what may be the minimum itself, or not on every way there" {
    try expectRemainders(
        \\fn above(t: i64) ?i64 { if (t > 1000) return null; return t - @divFloor(t, 86400) * 86400; }
        \\fn other(t: i64, from: i64) ?i64 { if (t < from) return null; return t - @divFloor(t, 86400) * 86400; }
        \\fn local(t: i64, from: *const i64) ?i64 { const first = from.*; if (t < first) return null; return t - @divFloor(t, 86400) * 86400; }
        \\fn noted(t: i64) i64 { if (t < 0) note(); return t - @divFloor(t, 86400) * 86400; }
        \\fn after(t: i64) i64 { const rest = t - @divFloor(t, 86400) * 86400; assert(t > 0); return rest; }
        \\fn unequal(t: i64) i64 { if (t != 5) return t - @divFloor(t, 86400) * 86400; return 0; }
        \\fn past(t: i64) ?i64 { if (t < 0) return null; const u = t +% 9; return u - @divFloor(u, 86400) * 86400; }
    ,
        \\1:59 t - @divFloor(t, 86400) * 86400 | t | 86400
        \\2:70 t - @divFloor(t, 86400) * 86400 | t | 86400
        \\3:100 t - @divFloor(t, 86400) * 86400 | t | 86400
        \\4:50 t - @divFloor(t, 86400) * 86400 | t | 86400
        \\5:37 t - @divFloor(t, 86400) * 86400 | t | 86400
        \\6:45 t - @divFloor(t, 86400) * 86400 | t | 86400
        \\7:73 u - @divFloor(u, 86400) * 86400 | u | 86400
        \\
    );
}

test "after more comparisons than are looked at, a dividend is taken as held" {
    const one = "if (n > 1) note(); ";
    const end = "return t - @divFloor(t, 86400) * 86400; }";
    comptime var asked: []const u8 = "fn f(t: i64, n: i64) i64 { ";
    inline for (0..Tests.most) |_| asked = asked ++ one;
    try expectRemainders(asked ++ end, std.fmt.comptimePrint("1:{d} t - @divFloor(t, 86400) * 86400 | t | 86400\n", .{asked.len + "return ".len + 1}));
    try expectRemainders(asked ++ one ++ end, "");
}

test "not a divisor whose multiple the minimum is, nor one that is refused" {
    try expectRemainders(
        \\fn eight(t: i64) i64 { return t - @divFloor(t, 8) * 8; }
        \\fn page(t: isize) isize { return t - @divFloor(t, 1 << 12) * (1 << 12); }
        \\fn one(t: i32) i32 { return t - @divFloor(t, 1) * 1; }
        \\fn wide(t: i200) i200 { return t - @divFloor(t, 16) * 16; }
        \\fn zero(t: i64) i64 { return t - @divFloor(t, 0) * 0; }
        \\fn none(t: i0) i0 { return t - @divFloor(t, 1) * 1; }
    , "");
    try expectRemainders(
        \\fn ofWide(t: i200) i200 { return t - @divFloor(t, 7) * 7; }
        \\fn ofWidest(t: i128) i128 { return t - @divFloor(t, 7) * 7; }
    ,
        \\1:34 t - @divFloor(t, 7) * 7 | t | 7
        \\2:36 t - @divFloor(t, 7) * 7 | t | 7
        \\
    );
}

test "a product made in the dividend's own type, whatever is written of it (#500)" {
    try expectRemainders(
        \\fn same(t: i64) i64 { const days: i64 = @divFloor(t, 86400); return t - days * 86400; }
        \\fn narrower(t: i64, per: i32) i64 { return t - @divFloor(t, per) * per; }
    ,
        \\1:69 t - days * 86400 | t | 86400
        \\2:44 t - @divFloor(t, per) * per | t | per
        \\
    );
}

test "not a remainder that overflows: a product made in a wider type, a call between that can change the dividend (#500)" {
    try expectRemainders(
        \\fn local(secs: i32) i64 { const days: i64 = @divFloor(secs, 86400); return secs - days * 86400; }
        \\fn divisor(secs: i32, per: i64) i64 { return secs - @divFloor(secs, per) * per; }
        \\fn alias(secs: i32) Days { const days: Days = @divFloor(secs, 86400); return secs - days * 86400; }
        \\fn called(s: *Stamp) i64 { const days = @divFloor(s.at, 86400); s.next(); return s.at - days * 86400; }
        \\const Stamp = struct { at: i64 };
    , "");
}
