//! Rule fifty-three, shifted: a difference shifted whole, with no
//! parentheses to say so.
//!
//!     return total -| server >> 10;
//!
//! A shift binds looser than `-` in Zig, as in C, Rust, Python and Java, so
//! this is `(total -| server) >> 10`. Somebody who writes `>> 10` for a
//! division by 1024 reads it with the precedence of a division, and Go and
//! Swift do bind a shift tighter than `-`. The compiler says nothing and
//! `zig fmt` adds no parentheses, and what comes out can be believed: a
//! round trip of 0 in the time client this came from (#583). Clang warns of
//! it in C by default (`-Wshift-op-parentheses`).
//!
//! Only a difference is reported: a `-`, `-%` or `-|` that is the left
//! operand of a `<<`, `<<|` or `>>` as it is. Of 37,000 shifts in 17,600
//! files, the standard library, the application repos, the public projects
//! and files found by searching for code that shifts, 486 are of a
//! difference in parentheses and none of one without: who means the whole
//! writes them. Six are of a bare sum, and four of those are right: fixed
//! point twice (`(a * f) + (b * g) >> 14`), a mu-law encoder, a byte taken
//! out. So a sum is left alone, and so is one on the right of a shift,
//! `1 << n - 1`, which is how that is written. A literal taken away before a
//! `>>` is too: `n - 1 >> 3` can only mean `(n - 1) >> 3`, as `1 >> 3` is 0.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const expect = @import("expect.zig");
const quoted = @import("quoted.zig");
const report = @import("report.zig");
const Types = @import("types.zig").Types;
const Finding = report.Finding;

/// Appends a finding for every difference shifted whole without
/// parentheses. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const shift: Node.Index = @fromBackingInt(@intCast(i));
        if (!isShift(tree.nodeTag(shift))) continue;
        const difference = tree.nodeData(shift).node_and_node[0];
        if (!isDifference(tree.nodeTag(difference))) continue;
        const from, const taken = tree.nodeData(difference).node_and_node;
        // A literal shifted right is another literal, which would have been
        // written.
        if (tree.nodeTag(shift) == .shr and isLiteral(tree.nodeTag(taken))) continue;
        const lhs = quoted.operand(tree.getNodeSource(from));
        const minus = tree.tokenSlice(tree.nodeMainToken(difference));
        const rhs = quoted.operand(tree.getNodeSource(taken));
        const operator = tree.tokenSlice(tree.nodeMainToken(shift));
        const by = quoted.operand(amount(t, shift));
        const zig = try arena.print("({s} {s} {s}) {s} {s}", .{ lhs, minus, rhs, operator, by });
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.nodeMainToken(shift)),
            .hint = try arena.print("write the parentheses for the one meant, `{s} {s} ({s} {s} {s})` or `{s}`", .{ lhs, minus, rhs, operator, by, zig }),
            .detail = .{ .shifted = .{ .zig = zig, .minus = minus } },
        });
    }
}

fn isShift(tag: Node.Tag) bool {
    return switch (tag) {
        .shl, .shl_sat, .shr => true,
        else => false,
    };
}

fn isDifference(tag: Node.Tag) bool {
    return switch (tag) {
        .sub, .sub_wrap, .sub_sat => true,
        else => false,
    };
}

fn isLiteral(tag: Node.Tag) bool {
    return switch (tag) {
        .number_literal, .char_literal => true,
        else => false,
    };
}

/// What follows the operator of `shift`, with the shifts that go on from it:
/// `n >> m` for the first of `a - b >> n >> m`, which either grouping takes
/// whole.
fn amount(t: Types, shift: Node.Index) []const u8 {
    const tree = t.tree;
    var last = shift;
    while (t.parents[@backingInt(last)].unwrap()) |parent| : (last = parent) {
        if (!isShift(tree.nodeTag(parent)) or tree.nodeData(parent).node_and_node[0] != last) break;
    }
    const end = tree.lastToken(last);
    return tree.source[tree.tokenStart(tree.nodeMainToken(shift) + 1) .. tree.tokenStart(end) + tree.tokenSlice(end).len];
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col as Zig groups it / hint`, in source order.
fn expectShifted(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        try out.writer.print("{d}:{d} {s} / {s}\n", .{ loc.line + 1, loc.column + 1, finding.detail.shifted.zig, finding.hint });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a difference shifted whole (#583)" {
    try expectShifted(
        \\const a1 = total -| server >> 10;
        \\const a2 = a - b >> n;
        \\const a3 = a -% b << n;
        \\const a4 = a - b <<| n;
        \\const a5 = a + b - c >> n;
        \\const a6 = a - b * c >> @intCast(n + 1);
        \\const a7 = limit - 1 << bits;
        \\const a8 = (a - b >> n) + 1;
        \\const a9 = when.until(now) -| ((went -| came) >> 12) * 1000 >> 20;
        \\fn f() void { x -= a - b >> n; }
    ,
        \\1:28 (total -| server) >> 10 / write the parentheses for the one meant, `total -| (server >> 10)` or `(total -| server) >> 10`
        \\2:18 (a - b) >> n / write the parentheses for the one meant, `a - (b >> n)` or `(a - b) >> n`
        \\3:19 (a -% b) << n / write the parentheses for the one meant, `a -% (b << n)` or `(a -% b) << n`
        \\4:18 (a - b) <<| n / write the parentheses for the one meant, `a - (b <<| n)` or `(a - b) <<| n`
        \\5:22 (a + b - c) >> n / write the parentheses for the one meant, `a + b - (c >> n)` or `(a + b - c) >> n`
        \\6:22 (a - b * c) >> @intCast(n + 1) / write the parentheses for the one meant, `a - (b * c >> @intCast(n + 1))` or `(a - b * c) >> @intCast(n + 1)`
        \\7:22 (limit - 1) << bits / write the parentheses for the one meant, `limit - (1 << bits)` or `(limit - 1) << bits`
        \\8:19 (a - b) >> n / write the parentheses for the one meant, `a - (b >> n)` or `(a - b) >> n`
        \\9:61 (when.until(now) -| ((went -| came) >> 12) * 1000) >> 20 / write the parentheses for the one meant, `when.until(now) -| (((went -| came) >> 12) * 1000 >> 20)` or `(when.until(now) -| ((went -| came) >> 12) * 1000) >> 20`
        \\10:26 (a - b) >> n / write the parentheses for the one meant, `a - (b >> n)` or `(a - b) >> n`
        \\
    );
}

test "the shifts that go on from it are part of both, and an operand too long or over lines is `...`" {
    try expectShifted(
        \\const b1 = a - b >> n >> m << k;
        \\const b2 = first_of_a_very_long_name.and_its_field.and_another_of_them.at_last - b >> n;
        \\const b3 = a - f(
        \\    b,
        \\) >> n;
        \\const b4 = a - b >> (c - d >> n);
    ,
        \\1:18 (a - b) >> n >> m << k / write the parentheses for the one meant, `a - (b >> n >> m << k)` or `(a - b) >> n >> m << k`
        \\2:84 (... - b) >> n / write the parentheses for the one meant, `... - (b >> n)` or `(... - b) >> n`
        \\5:3 (a - ...) >> n / write the parentheses for the one meant, `a - (... >> n)` or `(a - ...) >> n`
        \\6:28 (c - d) >> n / write the parentheses for the one meant, `c - (d >> n)` or `(c - d) >> n`
        \\6:18 (a - b) >> (c - d >> n) / write the parentheses for the one meant, `a - (b >> (c - d >> n))` or `(a - b) >> (c - d >> n)`
        \\
    );
}

test "not shifted: parentheses, a sum, a difference on the right, a literal before >>, other operators" {
    try expectShifted(
        \\const c1 = (a - b) >> n;
        \\const c2 = a - (b >> n);
        \\const c3 = a + b >> 1;
        \\const c4 = (a * f) + (b * g) >> 14;
        \\const c5 = a - b + c >> n;
        \\const c6 = 1 << n - 1;
        \\const c7 = n - 1 >> 3;
        \\const c8 = c - '0' >> 1;
        \\const c9 = a * b >> n;
        \\const d1 = -a >> n;
        \\const d2 = a - b & c;
        \\const d3 = a >> n >> m;
        \\const d4 = f(a - b) >> n;
        \\fn g() void { x >>= a - b; }
    , "");
}
