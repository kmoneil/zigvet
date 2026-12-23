//! Rule forty-six, untested: in a test, an `expect` that is the whole body
//! of `if (optional) |v|` with no `else`, on an optional the test made and
//! has said nothing of.
//!
//!     test "logging in gives the session a new cookie" {
//!         const before = cookie(false);
//!         const after = cookie(true).?;
//!         if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, after));
//!     }
//!
//! When `before` is null the test asserts nothing and passes, which is the
//! opposite of what its name says (#438). It compiles, and it goes on
//! passing when the code it was written to hold is deleted.
//!
//! What is reported is an `if (x) |v|` with no `else` that is a statement
//! of a `test` itself, where `x` is a `const` the test declares in a
//! statement of its own above it, and the body is nothing but `try` of
//! calls to functions named `expect...` (`try testing.expectEqual(...)`,
//! `try expect(...)`), one or a block of them. Not when another statement
//! after the `const` says something of `x`, before the `if` or below it
//! (#493): passes it to an `expect...` (`try testing.expect(x != null);`),
//! tests it against `null` (`if (x == null) return error.SkipZigTest;`),
//! or unwraps it (`x.?`, `x orelse return error.Missing`). Nor when the
//! `const` is given a `null` written out (`if (linux) 1 else null`), a case
//! the author knows of.
//!
//! The same `if` elsewhere is how a test says "when there is one, it is
//! this": on a case's field in a table of cases (`if (case.token) |want|`),
//! on a `var` that holds the turn before (`if (previous) |p|`), on a
//! loop's capture, or on what a call returns. Over the standard library,
//! eleven application repos and fourteen public projects there are 106 of
//! those, none a bug, and they are left.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const syntax = @import("syntax.zig");
const Types = @import("types.zig").Types;
const Finding = report.Finding;

/// How many of one test's `if`s are read back to where their optional is
/// declared. Each reading goes over the statements between, and a test
/// with more of them than this is not one anybody wrote.
const read_back = 16;

/// Appends a finding for every `if (x) |v|` with no `else` in a test whose
/// body only expects, on a `const` of the test nothing has been said of.
/// Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .test_decl) continue;
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, tree.nodeData(node).opt_token_and_node[1]) orelse continue;
        var read: usize = 0;
        for (statements, 0..) |statement, at| {
            const name = unwrapped(tree, statement) orelse continue;
            if (read == read_back) break;
            read += 1;
            const declared = declaredAt(tree, statements[0..at], name) orelse continue;
            if (writesNull(tree, tree.fullVarDecl(statements[declared]).?.ast.init_node.unwrap(), 0)) continue;
            if (said(tree, statements[declared + 1 ..], name)) continue;
            try findings.append(arena, .{
                .offset = tree.tokenStart(tree.firstToken(statement)),
                .hint = try arena.print("say what is expected of a null: `const v = {s} orelse return error.TestExpectedValue;`, or `try std.testing.expect({s} != null);` first, or `{s}.?` where a null is the test's own mistake", .{ name, name, name }),
                .detail = .{ .untested = .{ .optional = name } },
            });
        }
    }
}

/// The name `statement` unwraps, when it is `if (x) |v|` with no `else`
/// whose body only expects: `x`.
fn unwrapped(tree: *const Ast, statement: Node.Index) ?[]const u8 {
    const full = tree.fullIf(statement) orelse return null;
    if (full.ast.else_expr != .none or full.payload_token == null) return null;
    const optional = ints.unparen(tree, full.ast.cond_expr);
    if (tree.nodeTag(optional) != .identifier) return null;
    var buffer: [2]Node.Index = undefined;
    const body = tree.blockStatements(&buffer, full.ast.then_expr) orelse &[_]Node.Index{full.ast.then_expr};
    if (body.len == 0) return null;
    for (body) |expected| {
        if (!expects(tree, expected)) return null;
    }
    return tree.tokenSlice(tree.nodeMainToken(optional));
}

/// Whether `node` is `try` of a call to a function named `expect...`.
fn expects(tree: *const Ast, node: Node.Index) bool {
    if (tree.nodeTag(node) != .@"try") return false;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, tree.nodeData(node).node) orelse return false;
    return isExpect(tree, call.ast.fn_expr);
}

/// Whether `callee` names a function `expect...`: `expect`,
/// `testing.expectEqual`, `std.testing.expectEqualStrings`.
fn isExpect(tree: *const Ast, callee: Node.Index) bool {
    const name = switch (tree.nodeTag(callee)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
        .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
        else => return false,
    };
    return std.mem.startsWith(u8, name, "expect");
}

/// Where among `statements`, a test's own before the `if`, `name` is
/// declared a `const`: the last such statement. Null for a `var`, which
/// holds one thing and then another, and for a name the test's own
/// statements do not declare.
fn declaredAt(tree: *const Ast, statements: []const Node.Index, name: []const u8) ?usize {
    var at = statements.len;
    while (at > 0) {
        at -= 1;
        const decl = tree.fullVarDecl(statements[at]) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
        return if (tree.tokenTag(decl.ast.mut_token) == .keyword_const) at else null;
    }
    return null;
}

/// Whether `value` is a `null` written out, or may be one by a branch of
/// an `if` or a `switch` in it (`if (linux) 1 else null`): a case the
/// author knows of (#493).
fn writesNull(tree: *const Ast, value: ?Node.Index, depth: u8) bool {
    if (depth > 8) return false;
    const n = ints.unparen(tree, value orelse return false);
    if (tree.fullIf(n)) |full| {
        return writesNull(tree, full.ast.then_expr, depth + 1) or writesNull(tree, full.ast.else_expr.unwrap(), depth + 1);
    }
    if (tree.fullSwitch(n)) |full| {
        for (full.ast.cases) |case| if (writesNull(tree, tree.fullSwitchCase(case).?.ast.target_expr, depth + 1)) return true;
        return false;
    }
    return syntax.isNull(tree, n);
}

/// Whether one of `statements`, the test's after `name` is declared, says
/// something of it: it is among the tokens of a call to an `expect...`, it
/// is tested against `null` (`name == null`, `name != null`, or the other
/// way round), or it is unwrapped where a null fails the test (`name.?`,
/// `name orelse return error.Missing`). Not in an `if (name) |v|` that
/// only expects, which a null passes by.
fn said(tree: *const Ast, statements: []const Node.Index, name: []const u8) bool {
    for (statements) |statement| {
        if (unwrapped(tree, statement)) |of| if (std.mem.eql(u8, of, name)) continue;
        if (saidIn(tree, statement, name)) return true;
    }
    return false;
}

fn saidIn(tree: *const Ast, statement: Node.Index, name: []const u8) bool {
    const last = tree.lastToken(statement);
    var token = tree.firstToken(statement);
    // The `)` an `expect...` call's arguments end at, while inside one.
    var expected_until: ?Ast.TokenIndex = null;
    while (token <= last) : (token += 1) {
        if (expected_until) |end| {
            if (token > end) expected_until = null;
        }
        if (tree.tokenTag(token) != .identifier) continue;
        const text = tree.tokenSlice(token);
        if (expected_until == null and std.mem.startsWith(u8, text, "expect") and token < last and tree.tokenTag(token + 1) == .l_paren) {
            expected_until = closing(tree, token + 1, last);
            continue;
        }
        if (!std.mem.eql(u8, text, name)) continue;
        if (expected_until != null or againstNull(tree, token, last) or forced(tree, token, last)) return true;
    }
    return false;
}

/// Whether the name at `token` is unwrapped where a null does not go by
/// unseen: `x.?`, or `x orelse` with anything after it but a bare
/// `return`, a `break` or a `continue`.
fn forced(tree: *const Ast, token: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    if (token + 2 > last) return false;
    return switch (tree.tokenTag(token + 1)) {
        .period => tree.tokenTag(token + 2) == .question_mark,
        .keyword_orelse => switch (tree.tokenTag(token + 2)) {
            .keyword_break, .keyword_continue => false,
            .keyword_return => token + 3 <= last and tree.tokenTag(token + 3) != .semicolon,
            else => true,
        },
        else => false,
    };
}

/// The `)` that closes the `(` at `open`, or `last` when none does.
fn closing(tree: *const Ast, open: Ast.TokenIndex, last: Ast.TokenIndex) Ast.TokenIndex {
    var depth: usize = 0;
    var token = open;
    while (token <= last) : (token += 1) {
        switch (tree.tokenTag(token)) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return token;
            },
            else => {},
        }
    }
    return last;
}

/// Whether the name at `token` is tested against `null`: `x == null`,
/// `x != null`, `null == x` or `null != x`.
fn againstNull(tree: *const Ast, token: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    if (token + 2 <= last and isComparison(tree.tokenTag(token + 1)) and isNull(tree, token + 2)) return true;
    return token >= 2 and isComparison(tree.tokenTag(token - 1)) and isNull(tree, token - 2);
}

fn isComparison(tag: std.zig.Token.Tag) bool {
    return tag == .equal_equal or tag == .bang_equal;
}

fn isNull(tree: *const Ast, token: Ast.TokenIndex) bool {
    return tree.tokenTag(token) == .identifier and std.mem.eql(u8, tree.tokenSlice(token), "null");
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col optional`, in source order.
fn expectUntested(source: [:0]const u8, expected: []const u8) !void {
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
        try out.writer.print("{d}:{d} {s}\n", .{ loc.line + 1, loc.column + 1, finding.detail.untested.optional });
    }
    try expect.findings(@src(), expected, out.written());
}

test "an expect that is the whole body of an if on an optional the test made (#438)" {
    try expectUntested(
        \\test "cookie" { const before = cookie(false); const after = cookie(true).?; if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, after)); }
        \\test "block" { const found = find(1); if (found) |f| { try expectEqual(1, f.a); try testing.expectEqualStrings("x", f.b); } }
        \\test "typed" { const maybe: ?u8 = pick(); try run(); if (maybe) |m| try testing.expectEqual(1, m); }
        // Something said of another name.
        \\test "other" { const a = one(); const b = two(); try testing.expect(b != null); if (a) |v| try expect(v == 1); }
        \\test "two" { const a = one(); const b = two(); if (a) |v| try expect(v == 1); if ((b)) |v| try expect(v == 2); }
    ,
        \\1:77 before
        \\2:39 found
        \\3:54 maybe
        \\4:81 a
        \\5:48 a
        \\5:79 b
        \\
    );
}

test "an unwrap a null goes by unseen, or another if on it, says nothing of it (#493)" {
    try expectUntested(
        \\test "gone by" { const x = g(); if (x) |v| try expect(v == 1); const y = x orelse return; _ = y; }
        \\test "in a loop" { const x = g(); if (x) |v| try expect(v == 1); while (more()) { use(x orelse break); } }
        \\test "twice" { const x = g(); if (x) |v| try expect(v == 1); if (x) |v| try expect(x.? == v); }
        \\test "given null" { const x = g(null); if (x) |v| try expect(v == 1); }
    ,
        \\1:33 x
        \\2:35 x
        \\3:31 x
        \\3:62 x
        \\4:40 x
        \\
    );
}

test "not untested: a null dealt with after the if, by an unwrap, or written in the initializer (#493)" {
    try expectUntested(
        \\test "after" { const x = g(); if (x) |v| try expect(v == 1); try std.testing.expect(x != null); }
        \\test "return" { const x = g(); if (x) |v| try expect(v == 1); if (x == null) return error.Missing; }
        \\test "forced" { const x = g(); _ = x orelse return error.Missing; if (x) |v| try expect(v == 1); }
        \\test "unwrapped" { const x = g(); if (x) |v| try expect(v == 1); use(x.?); }
        \\test "default" { const x = g(); if (x) |v| try expect(v == 1); use(x orelse 0); }
        \\test "by system" { const x: ?u8 = if (linux) 1 else null; if (x) |v| try expect(v == 1); }
        \\test "by tag" { const x: ?u8 = switch (os) { .linux => 1, else => null }; if (x) |v| try expect(v == 1); }
    , "");
}

test "not untested: an else, something said of it first, a var, a field, a loop's, a body that does more, not a test (#438)" {
    try expectUntested(
        \\test "else" { const before = cookie(false); if (before) |v| try expect(v.len > 0) else return error.TestExpectedValue; }
        // Said first: expected not to be null, or tested against it.
        \\test "expected" { const before = cookie(false); try std.testing.expect(before != null); if (before) |v| try expect(v.len > 0); }
        \\test "equal" { const before = cookie(false); try testing.expectEqual(null, other); try testing.expectEqualDeep(want, before); if (before) |v| try expect(v.len > 0); }
        \\test "skipped" { const before = cookie(false); if (before == null) return error.SkipZigTest; if (before) |v| try expect(v.len > 0); }
        \\test "reversed" { const before = cookie(false); if (null != before) count += 1; if (before) |v| try expect(v.len > 0); }
        // When there is one, it is this: the turn before, a case's field,
        // a loop's capture, what a call returns.
        \\test "var" { var previous: ?u8 = null; previous = next(); if (previous) |p| try expect(p < 9); }
        \\test "var, made" { var previous = first(); previous = next(); if (previous) |p| try expect(p < 9); }
        \\test "field" { const case = cases[0]; if (case.token) |want| try testing.expectEqualStrings(want, got); }
        \\test "loop" { for (cases) |case| { const want = case.want; if (want) |w| try expect(w == 1); } }
        \\test "capture" { for (held) |handle| if (handle) |h| try expect(h != 0); }
        \\test "call" { if (p.end(0x07)) |c| try testing.expect(c.* != .unknown); }
        // Not only an expect, or none.
        \\test "more" { const before = cookie(false); if (before) |v| { defer free(v); try expect(v.len > 0); } }
        \\test "checked" { const before = cookie(false); if (before) |v| try check(v); if (before) |_| {} if (before) |v| _ = expect(v.len > 0) catch {}; }
        \\test "no capture" { const ready = poll(); if (ready) try expect(true); }
        // Not a statement of a test, or not its own name.
        \\const global: ?u8 = null;
        \\test "global" { if (global) |g| try expect(g == 1); }
        \\test "global, later" { try run(); if (global) |g| try expect(g == 1); }
        \\fn helper() !void { const before = cookie(false); if (before) |v| try expect(v.len > 0); }
        \\test "nested" { { const before = cookie(false); if (before) |v| try expect(v.len > 0); } }
    , "");
}

test "a test of many such ifs has its first sixteen read (#438)" {
    const gpa = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    try source.writer.writeAll("test \"many\" {\n");
    for (0..40) |i| {
        try source.writer.print("const a{d} = one();\nif (a{d}) |v| try expect(v == 1);\n", .{ i, i });
        if (i < read_back) try expected.writer.print("{d}:1 a{d}\n", .{ 2 * i + 3, i });
    }
    try source.writer.writeAll("}\n");
    const text = try gpa.dupeSentinel(u8, source.written(), 0);
    defer gpa.free(text);
    try expectUntested(text, expected.written());
}
