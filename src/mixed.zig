//! Rule forty-five, mixed: `&`, `^` and `|` mixed without parentheses in
//! an order Zig groups one way and C the other.
//!
//!     return a | b & c;
//!
//! Zig gives `&`, `^` and `|` one precedence and groups them left to right,
//! so this is `(a | b) & c`. C, C++, Java, JavaScript, Rust and Python bind
//! `&` tighter than `^` and `^` tighter than `|`, and read `a | (b & c)`.
//! The compiler says nothing, `zig fmt` adds no parentheses, and the two
//! differ only for a bit set in `a` and not in `c`, so a test can pass over
//! it: `0x80 | x & 0x3f` loses the 0x80.
//!
//! What is reported is a chain of these operators, with no parentheses
//! between them, where one is tighter in C than the one before it: an `&`
//! after a `|` or a `^`, a `^` after a `|`. That is exactly where the two
//! groupings differ. `a & b | c` and `a & b ^ c` are the same in both.
//!
//! A chain is reported once, at the first such operator, with the whole of
//! it grouped as Zig groups it and as C does: parentheses around two of the
//! operands of `a | b & c & d` would leave `a | (b & c) & d`, which is
//! still not what C reads.
//!
//! Over the standard library, the application repos and the public
//! projects no code has the shape, and over 400 mixes are written with the
//! parentheses: whoever knows Zig's grouping writes them, so there is no
//! deliberate use to leave out.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const expect = @import("expect.zig");
const report = @import("report.zig");
const Types = @import("types.zig").Types;
const Finding = report.Finding;

/// Appends a finding for every chain of `&`, `^` and `|` Zig and C group
/// differently. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    // The operators that are the left operand of another in their chain,
    // which is read once, from its last operator. The parser adds a node
    // after its operands, so the last is met first going backwards.
    var inner: std.bit_set.Dynamic = try .initEmpty(arena, tree.nodes.len);
    var chain: Chain = .{ .tree = tree };
    var i = tree.nodes.len;
    while (i > 0) {
        i -= 1;
        const last: Node.Index = @fromBackingInt(@intCast(i));
        if (tightness(tree, last) == null or inner.isSet(i)) continue;
        try chain.read(arena, last, &inner);
        const at = chain.firstTighter() orelse continue;
        const zig = try chain.asZig(arena);
        const c = try chain.asC(arena);
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.nodeMainToken(chain.operators.items[at])),
            .hint = try arena.print("write the parentheses for the one meant, `{s}` or `{s}`", .{ c, zig }),
            .detail = .{ .mixed = .{ .zig = zig, .c = c } },
        });
    }
}

/// How tightly C binds `node`'s operator, `&` tightest; null for a node
/// that is not an `&`, `^` or `|`.
fn tightness(tree: *const Ast, node: Node.Index) ?u2 {
    return switch (tree.nodeTag(node)) {
        .bit_or => 0,
        .bit_xor => 1,
        .bit_and => 2,
        else => null,
    };
}

/// Operators of one chain, `a | b & c`, and what they join, both in source
/// order: one more operand than operators.
const Chain = struct {
    tree: *const Ast,
    operators: std.ArrayList(Node.Index) = .empty,
    operands: std.ArrayList(Node.Index) = .empty,

    /// Reads the chain that ends with the operator `last`, marking the
    /// others of it in `inner`.
    fn read(chain: *Chain, arena: Allocator, last: Node.Index, inner: *std.bit_set.Dynamic) Allocator.Error!void {
        chain.operators.clearRetainingCapacity();
        chain.operands.clearRetainingCapacity();
        var node = last;
        while (tightness(chain.tree, node) != null) {
            const lhs, const rhs = chain.tree.nodeData(node).node_and_node;
            try chain.operators.append(arena, node);
            try chain.operands.append(arena, rhs);
            inner.set(@backingInt(node));
            node = lhs;
        }
        try chain.operands.append(arena, node);
        std.mem.reverse(Node.Index, chain.operators.items);
        std.mem.reverse(Node.Index, chain.operands.items);
    }

    fn tight(chain: Chain, operator: usize) u2 {
        return tightness(chain.tree, chain.operators.items[operator]).?;
    }

    /// The first operator C binds tighter than the one before it.
    fn firstTighter(chain: Chain) ?usize {
        for (1..chain.operators.items.len) |k| {
            if (chain.tight(k) > chain.tight(k - 1)) return k;
        }
        return null;
    }

    /// The chain as Zig groups it: `(a | b) & c`. A run of one operator
    /// needs no parentheses inside it.
    fn asZig(chain: Chain, arena: Allocator) Allocator.Error![]const u8 {
        var out: Writer.Allocating = .init(arena);
        chain.writeZig(&out.writer) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeZig(chain: Chain, w: *Writer) Writer.Error!void {
        const count = chain.operators.items.len;
        for (1..count) |k| {
            if (chain.tight(k) != chain.tight(k - 1)) try w.writeByte('(');
        }
        try chain.writeOperand(w, 0);
        for (0..count) |k| {
            if (k > 0 and chain.tight(k) != chain.tight(k - 1)) try w.writeByte(')');
            try chain.writeOperator(w, k);
            try chain.writeOperand(w, k + 1);
        }
    }

    /// The chain as C groups it: `a | (b & c)`.
    fn asC(chain: Chain, arena: Allocator) Allocator.Error![]const u8 {
        var out: Writer.Allocating = .init(arena);
        chain.writeC(&out.writer, 0, chain.operands.items.len) catch return error.OutOfMemory;
        return out.written();
    }

    /// Writes the operands from `from` up to `to` as C groups them: split
    /// at the loosest operator between them, each part of more than one in
    /// parentheses. A part's operators are all tighter, so this goes no
    /// deeper than there are operators to tell apart, three.
    fn writeC(chain: Chain, w: *Writer, from: usize, to: usize) Writer.Error!void {
        if (to - from == 1) return chain.writeOperand(w, from);
        var loosest: u2 = std.math.maxInt(u2);
        for (from..to - 1) |k| loosest = @min(loosest, chain.tight(k));
        var start = from;
        for (from..to) |k| {
            const ends = k + 1 == to;
            if (!ends and chain.tight(k) != loosest) continue;
            const several = k > start;
            if (several) try w.writeByte('(');
            try chain.writeC(w, start, k + 1);
            if (several) try w.writeByte(')');
            if (!ends) try chain.writeOperator(w, k);
            start = k + 1;
        }
    }

    fn writeOperator(chain: Chain, w: *Writer, k: usize) Writer.Error!void {
        try w.print(" {s} ", .{chain.tree.tokenSlice(chain.tree.nodeMainToken(chain.operators.items[k]))});
    }

    /// Writes an operand as it is in the source, or `...` for one too long
    /// to read in a message, or on more than one line. That also keeps what
    /// is written of a chain in an operand of a chain, and so on down, from
    /// growing with the depth.
    fn writeOperand(chain: Chain, w: *Writer, k: usize) Writer.Error!void {
        const text = chain.tree.getNodeSource(chain.operands.items[k]);
        const shown = text.len <= max_operand and std.mem.findScalar(u8, text, '\n') == null;
        try w.writeAll(if (shown) text else "...");
    }
};

/// The longest operand quoted whole, in bytes.
const max_operand = 60;

/// Runs the rule over `source` and compares one line per finding,
/// `line:col as Zig groups it / as C does`, in source order.
fn expectMixed(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.reverse(Finding, findings.items);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const m = finding.detail.mixed;
        try out.writer.print("{d}:{d} {s} / {s}\n", .{ loc.line + 1, loc.column + 1, m.zig, m.c });
    }
    try expect.findings(@src(), expected, out.written());
}

test "an operator C binds tighter than the one before it (#415)" {
    try expectMixed(
        \\const a1 = a | b & c;
        \\const a2 = a ^ b & c;
        \\const a3 = a | b ^ c;
        \\const a4 = 0x80 | x & 0x3f;
        \\const a5 = @as(u16, hi) << 8 | lo & 0xff;
        \\fn f() void { w.* = once | opposite & up_left; }
        \\fn g() void { flags |= a | b & c; }
        \\const a6 = if (a | b & c == 0) 1 else 2;
        \\const a7 = opt orelse 0 | b & c;
    ,
        \\1:18 (a | b) & c / a | (b & c)
        \\2:18 (a ^ b) & c / a ^ (b & c)
        \\3:18 (a | b) ^ c / a | (b ^ c)
        \\4:21 (0x80 | x) & 0x3f / 0x80 | (x & 0x3f)
        \\5:35 (@as(u16, hi) << 8 | lo) & 0xff / @as(u16, hi) << 8 | (lo & 0xff)
        \\6:37 (once | opposite) & up_left / once | (opposite & up_left)
        \\7:30 (a | b) & c / a | (b & c)
        \\8:22 (a | b) & c / a | (b & c)
        \\9:29 (opt orelse 0 | b) & c / opt orelse 0 | (b & c)
        \\
    );
}

test "a chain is reported once, with the whole of it grouped both ways" {
    try expectMixed(
        \\const b1 = a | b & c & d;
        \\const b2 = a | b | c & d;
        \\const b3 = a | b ^ c & d;
        \\const b4 = a & b | c & d;
        \\const b5 = a | b & c | d & e;
        \\const b6 = a ^ b & c | d ^ e & f & g;
    ,
        \\1:18 (a | b) & c & d / a | (b & c & d)
        \\2:22 (a | b | c) & d / a | b | (c & d)
        \\3:18 ((a | b) ^ c) & d / a | (b ^ (c & d))
        \\4:22 ((a & b) | c) & d / (a & b) | (c & d)
        \\5:18 (((a | b) & c) | d) & e / a | (b & c) | (d & e)
        \\6:18 ((((a ^ b) & c) | d) ^ e) & f & g / (a ^ (b & c)) | (d ^ (e & f & g))
        \\
    );
}

test "a chain in an operand of another is its own, and an operand too long or over lines is `...`" {
    try expectMixed(
        \\const c1 = a | (b | c & d) & e;
        \\const c2 = f(a | b & c) & d;
        \\const c3 = first_of_a_very_long_name.and_its_field.and_another_of_them.at_last | b & c;
        \\const c4 = a |
        \\    f(
        \\        b,
        \\    ) & c;
        \\const c5 = a |
        \\    b & c;
    ,
        \\1:23 (b | c) & d / b | (c & d)
        \\1:28 (a | (b | c & d)) & e / a | ((b | c & d) & e)
        \\2:20 (a | b) & c / a | (b & c)
        \\3:84 (... | b) & c / ... | (b & c)
        \\7:7 (a | ...) & c / a | (... & c)
        \\9:7 (a | b) & c / a | (b & c)
        \\
    );
}

test "not mixed where the two agree: looser after tighter, one operator, parentheses, other operators" {
    try expectMixed(
        \\const d1 = a & b | c;
        \\const d2 = a & b ^ c;
        \\const d3 = a ^ b | c;
        \\const d4 = a & b ^ c | d;
        \\const d5 = a | b | c;
        \\const d6 = (a | b) & c;
        \\const d7 = a | (b & c);
        \\const d8 = (a | b) & (c ^ d);
        \\const d9 = a | b << c;
        \\const e1 = a | b + c;
        \\const e2 = a & b == c;
        \\const e3 = a orelse b & c;
        \\const e4 = a || b;
        \\const e5 = a or b and c;
        \\const e6 = a | f(b & c);
        \\fn f() void { x &= a | b; }
    , "");
}

test "a chain as long as a file is read once" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try source.appendSlice(gpa, "const x = a");
    for (0..2_000) |_| try source.appendSlice(gpa, " | b & c");
    try source.append(gpa, ';');
    const text = try source.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(text);
    var tree = try Ast.parse(gpa, text, .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    try std.testing.expectEqual(1, findings.items.len);
}
