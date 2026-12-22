//! Rule forty-one, skipped: a `return error.SkipZigTest` with an
//! `errdefer` in scope that prints or logs, or a test that skips without
//! saying so.
//!
//!     test "a probe" {
//!         const out = probe();
//!         errdefer std.debug.print("stdout {s}\n", .{out});
//!         if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
//!         try std.testing.expectEqualStrings("ok", out);
//!     }
//!
//! A skip is an error return, so every `errdefer` in scope runs on it, and
//! one written to show what a failure saw shows it for a test that only
//! skipped (#382). The test runner counts the test skipped, but what it
//! printed is the test's stderr: `zig build test` shows it with a `failed
//! command:` line on a run that passes, and a project that wants a passing
//! run silent fails its own check wherever the skip is taken. Through
//! `std.log.err` it is worse: the runner counts an error logged as a
//! failure, so the test that only skipped fails the run.
//!
//! What is reported is a `return error.SkipZigTest`, in a test or a
//! function, with an `errdefer` before it in a block around it, in the
//! same function, whose expression calls `std.debug.print`, `std.log.err`
//! or `std.log.warn`, straight or through names the file declares
//! (`const log = std.log.scoped(.db);` and `log.err`). It is reported on
//! the return, naming the `errdefer` nearest it that logs an error, or
//! else the nearest that prints.
//!
//! An `errdefer` has no way to tell a skip from a failure: Zig 0.17 gives
//! it no capture of the error (`errdefer |err|` does not parse). The fix
//! is to test for the skip before the `errdefer` is set.
//!
//! Not reported: an `errdefer` that frees, closes or does anything but
//! print, which a skip should run as a failure does; `std.log.info` and
//! `std.log.debug`, which print nothing at the test runner's default
//! level; a `defer`, which prints on a pass too; an `errdefer` after the
//! skip, in a block that ended before it, or in a function around the one
//! it returns from; and a skip from a call (`try requireNetwork()`), whose
//! errors are not followed.
//!
//! The other way round is a skip nobody is told of (#439):
//!
//!     test "postgres: a login waits for the row's lock" {
//!         if (dialect != .postgres) return;
//!         ...
//!     }
//!
//! The runner counts a test that returns as passed, so "all tests passed"
//! covers one that ran nothing. What is reported is a `return` with no
//! value under an `if` with no `else`, among a test's own statements,
//! before the first that holds a `try` or a call of an `expect...`, in a
//! test that has such a statement after it (`unsaid`). A test that tests
//! nothing either way, a `test { _ = @import("x.zig"); }`, has nothing to
//! skip.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");
const Types = types.Types;

/// Appends a finding for every `return error.SkipZigTest` that runs an
/// `errdefer` that prints or logs. Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var t: ?Types = null;
    // The nodes still to read of a statement, kept from one to the next.
    var scratch: std.ArrayList(Node.Index) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) == .test_decl) try unsaid(arena, tree, node, findings, &scratch);
        if (!isSkip(tree, node)) continue;
        if (t == null) t = try .init(arena, tree);
        const armed = try printing(arena, t.?, node) orelse continue;
        const at = report.location(tree.source, tree.tokenStart(tree.firstToken(armed.statement)));
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = hint,
            .detail = .{ .skipped = .{
                .call = tree.getNodeSource(armed.callee),
                .line = at.line + 1,
                .fails = armed.fails,
            } },
        });
    }
}

const hint = "test for the skip and return it before the `errdefer` is set: an `errdefer` cannot tell a skip from a failure";

/// Appends a finding for each bare `return` the test `test_decl` leaves
/// by before it has tested anything (#439): `if (dialect != .postgres)
/// return;` among its first statements, before any `try` and any call
/// of an `expect...`. The test runner counts such a test passed, where
/// `return error.SkipZigTest` has it counted skipped. `scratch` is
/// `tests`'s.
fn unsaid(arena: Allocator, tree: *const Ast, test_decl: Node.Index, findings: *std.ArrayList(Finding), scratch: *std.ArrayList(Node.Index)) Allocator.Error!void {
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, tree.nodeData(test_decl).opt_token_and_node[1]) orelse return;
    // Kept only if the test goes on to test something: one that tests
    // nothing either way has nothing to skip.
    const found = findings.items.len;
    for (statements) |statement| {
        if (try bareReturn(arena, tree, statement, scratch)) |left| {
            try findings.append(arena, .{
                .offset = tree.tokenStart(tree.firstToken(left)),
                .hint = "say it is skipped, `return error.SkipZigTest;`, which the runner counts apart from the tests that passed",
                .detail = .{ .skipped = .{ .call = tree.getNodeSource(tree.fullIf(statement).?.ast.cond_expr), .unsaid = true } },
            });
            // A probe in its condition is not the test.
            continue;
        }
        if (try tests(arena, tree, statement, scratch)) return;
    }
    findings.shrinkRetainingCapacity(found);
}

/// The `return` with no value that `statement` leaves by, when it is an
/// `if` with no `else` and no capture whose branch is that `return`,
/// alone or at the end of a block that tests nothing before it (`{
/// std.debug.print("no database\n", .{}); return; }`).
fn bareReturn(arena: Allocator, tree: *const Ast, statement: Node.Index, scratch: *std.ArrayList(Node.Index)) Allocator.Error!?Node.Index {
    const full = tree.fullIf(statement) orelse return null;
    if (full.ast.else_expr != .none or full.payload_token != null) return null;
    var buffer: [2]Node.Index = undefined;
    const body = tree.blockStatements(&buffer, full.ast.then_expr) orelse &[_]Node.Index{full.ast.then_expr};
    if (body.len == 0) return null;
    const last = body[body.len - 1];
    if (tree.nodeTag(last) != .@"return" or tree.nodeData(last).opt_node != .none) return null;
    for (body[0 .. body.len - 1]) |before| {
        if (try tests(arena, tree, before, scratch)) return null;
    }
    return last;
}

/// Whether `node` holds a `try` or a call of a function named
/// `expect...`: where a test starts to test. `scratch` holds the nodes
/// still to read.
fn tests(arena: Allocator, tree: *const Ast, node: Node.Index, nodes: *std.ArrayList(Node.Index)) Allocator.Error!bool {
    nodes.clearRetainingCapacity();
    try nodes.append(arena, node);
    while (nodes.pop()) |n| {
        if (tree.nodeTag(n) == .@"try") return true;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, n)) |call| {
            const callee = call.ast.fn_expr;
            const name = switch (tree.nodeTag(callee)) {
                .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
                .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
                else => "",
            };
            if (std.mem.startsWith(u8, name, "expect")) return true;
        }
        try children.append(arena, tree, n, nodes);
    }
    return false;
}

/// Whether `node` is `return error.SkipZigTest`.
fn isSkip(tree: *const Ast, node: Node.Index) bool {
    if (tree.nodeTag(node) != .@"return") return false;
    const value = ints.unparen(tree, tree.nodeData(node).opt_node.unwrap() orelse return false);
    if (tree.nodeTag(value) != .error_value) return false;
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value) + 2), "SkipZigTest");
}

/// An `errdefer` that prints or logs, and the call that does.
const Armed = struct {
    statement: Node.Index,
    callee: Node.Index,
    /// Whether it logs an error, which the test runner counts a failure.
    fails: bool,
};

/// The `errdefer` nearest `skip` that logs an error, which fails the run,
/// or else the nearest that prints: before it in a block around it, in the
/// same function or test.
fn printing(arena: Allocator, t: Types, skip: Node.Index) Allocator.Error!?Armed {
    const tree = t.tree;
    var found: ?Armed = null;
    var child = skip;
    var up = t.parents[@backingInt(skip)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        switch (tree.nodeTag(parent)) {
            .fn_decl, .test_decl => break,
            else => {},
        }
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, parent) orelse continue;
        const at = std.mem.findScalar(Node.Index, statements, child) orelse continue;
        var before = at;
        while (before > 0) {
            before -= 1;
            if (tree.nodeTag(statements[before]) != .@"errdefer") continue;
            const armed = try prints(arena, t, statements[before]) orelse continue;
            if (armed.fails) return armed;
            found = found orelse armed;
        }
    }
    return found;
}

/// The `errdefer` `statement` as one that prints or logs.
fn prints(arena: Allocator, t: Types, statement: Node.Index) Allocator.Error!?Armed {
    const tree = t.tree;
    var stack: std.ArrayList(Node.Index) = .empty;
    try stack.append(arena, statement);
    while (stack.pop()) |node| {
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, node)) |call| switch (named(t, call.ast.fn_expr, 0)) {
            .print, .warn => return .{ .statement = statement, .callee = call.ast.fn_expr, .fails = false },
            .err => return .{ .statement = statement, .callee = call.ast.fn_expr, .fails = true },
            else => {},
        };
        try children.append(arena, tree, node, &stack);
    }
    return null;
}

/// What a name or a field reached from one names, of what this rule
/// follows to `std.debug.print`, `std.log.err` and `std.log.warn`.
const Named = enum { other, std, debug, log, scoped, print, err, warn };

/// What `node` names: `std` through `@import("std")`, a field of it, a
/// scope `std.log.scoped(...)` makes, or a `const` of the file set to one.
/// `depth` counts the names followed, which alone can go round.
fn named(t: Types, node: Node.Index, depth: u8) Named {
    const tree = t.tree;
    if (depth > 4) return .other;
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .identifier => return named(t, declaredAs(t, n) orelse return .other, depth + 1),
        .field_access => {
            const object, const field = tree.nodeData(n).node_and_token;
            return member(named(t, object, depth), tree.tokenSlice(field));
        },
        .builtin_call_two, .builtin_call_two_comma => {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "@import")) return .other;
            const path = tree.nodeData(n).opt_node_and_opt_node[0].unwrap() orelse return .other;
            return if (std.mem.eql(u8, tree.getNodeSource(path), "\"std\"")) .std else .other;
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var buffer: [1]Node.Index = undefined;
            return if (named(t, tree.fullCall(&buffer, n).?.ast.fn_expr, depth) == .scoped) .log else .other;
        },
        else => return .other,
    }
}

/// The field `field` of what `of` names.
fn member(of: Named, field: []const u8) Named {
    const fields = [_]struct { Named, []const u8, Named }{
        .{ .std, "debug", .debug },   .{ .std, "log", .log },
        .{ .debug, "print", .print }, .{ .log, "scoped", .scoped },
        .{ .log, "default", .log },   .{ .log, "err", .err },
        .{ .log, "warn", .warn },
    };
    for (fields) |entry| {
        if (of == entry[0] and std.mem.eql(u8, field, entry[1])) return entry[2];
    }
    return .other;
}

/// The initializer of the declaration the name `use` is, a member of a
/// container around it. A namespace or a function can only be held by a
/// `const`, so a `var` is never one of them.
fn declaredAs(t: Types, use: Node.Index) ?Node.Index {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var around = t.enclosingContainer(use);
    while (around) |container| : (around = t.enclosingContainer(container)) {
        const decl = types.memberDecl(tree, container, name) orelse continue;
        return tree.fullVarDecl(decl).?.ast.init_node.unwrap();
    }
    return null;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col call (line n)`, with `fails` for an error logged.
fn expectSkipped(source: [:0]const u8, expected: []const u8) !void {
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
        const s = finding.detail.skipped;
        if (s.unsaid) {
            try out.writer.print("{d}:{d} unsaid when {s}\n", .{ loc.line + 1, loc.column + 1, s.call });
            continue;
        }
        try out.writer.print("{d}:{d} {s} (line {d}{s})\n", .{ loc.line + 1, loc.column + 1, s.call, s.line, if (s.fails) ", fails" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a skip with an errdefer in scope that prints or logs (#382)" {
    try expectSkipped(
        \\const std = @import("std");
        \\test "printed" {
        \\    const out = probe();
        \\    errdefer std.debug.print("stdout {s}\n", .{out});
        \\    if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
        \\    try std.testing.expectEqualStrings("ok", out);
        \\}
        \\test "logged" { errdefer std.log.err("state {d}", .{1}); return error.SkipZigTest; }
        \\test "warned" { errdefer std.log.warn("state {d}", .{1}); return error.SkipZigTest; }
        \\const log = std.log.scoped(.db);
        \\test "scoped" { errdefer log.err("state", .{}); return error.SkipZigTest; }
        \\const print = std.debug.print;
        \\test "aliased" { errdefer print("state", .{}); return error.SkipZigTest; }
        \\const debug = std.debug;
        \\test "module" { errdefer debug.print("state", .{}); return error.SkipZigTest; }
        \\test "imported" { errdefer @import("std").debug.print("state", .{}); return error.SkipZigTest; }
        \\test "default" { errdefer std.log.default.warn("state", .{}); return error.SkipZigTest; }
        \\test "nested" { errdefer std.debug.print("state", .{}); while (more()) { if (skip()) return error.SkipZigTest; } }
        \\test "caught" { errdefer std.debug.print("state", .{}); const v = probe() catch return error.SkipZigTest; _ = v; }
        \\test "block" { errdefer { std.debug.print("state", .{}); } return error.SkipZigTest; }
        \\fn require() !void { errdefer std.debug.print("state", .{}); return error.SkipZigTest; }
        \\test "nearest" {
        \\    errdefer std.debug.print("a", .{});
        \\    errdefer std.debug.print("b", .{});
        \\    errdefer gpa.free(x);
        \\    return error.SkipZigTest;
        \\}
        \\test "an error logged first" {
        \\    errdefer std.log.err("a", .{});
        \\    errdefer std.debug.print("b", .{});
        \\    return error.SkipZigTest;
        \\}
    ,
        \\5:49 std.debug.print (line 4)
        \\8:58 std.log.err (line 8, fails)
        \\9:59 std.log.warn (line 9)
        \\11:49 log.err (line 11, fails)
        \\13:48 print (line 13)
        \\15:53 debug.print (line 15)
        \\16:70 @import("std").debug.print (line 16)
        \\17:63 std.log.default.warn (line 17)
        \\18:86 std.debug.print (line 18)
        \\19:81 std.debug.print (line 19)
        \\20:60 std.debug.print (line 20)
        \\21:62 std.debug.print (line 21)
        \\26:5 std.debug.print (line 24)
        \\31:5 std.log.err (line 29, fails)
        \\
    );
}

test "a test that leaves by a bare return before it has tested anything (#439)" {
    try expectSkipped(
        \\test "lock" { if (dialect != .postgres) return; try std.testing.expect(true); }
        \\test "block" { const os = builtin.os.tag; defer done(); if (os == .windows) { return; } try run(); }
        // What the block does before it leaves tests nothing.
        \\test "said" { if (!enabled) { std.debug.print("no database\n", .{}); return; } try run(); }
        \\test "two" { if (comptime !supports_threads) return; if (builtin.single_threaded) return; try run(); }
        // A probe in the condition is not the test.
        \\test "probe" { if (!try reachable()) return; try run(); }
    ,
        \\1:41 unsaid when dialect != .postgres
        \\2:79 unsaid when os == .windows
        \\3:70 unsaid when !enabled
        \\4:46 unsaid when comptime !supports_threads
        \\4:83 unsaid when builtin.single_threaded
        \\5:38 unsaid when !try reachable()
        \\
    );
}

test "not a test left unsaid: a skip, after it has tested, an else, a capture, a value, not a test's own statement (#439)" {
    try expectSkipped(
        \\test "skip" { if (dialect != .postgres) return error.SkipZigTest; try run(); }
        \\test "after a try" { try run(); if (done) return; try more(); }
        \\test "after an expect" { expect(ready) catch unreachable; if (done) return; }
        \\test "after a try in a declaration" { const db = try open(); if (db.empty) return; try run(db); }
        \\test "else" { if (small) return else try run(); }
        \\test "capture" { if (maybe) |_| return; try run(); }
        \\test "tested before leaving" { if (bad) { try cleanup(); return; } try run(); }
        \\test "nothing after" { if (bad) { return; } }
        \\test "nothing tested after" { if (bad) return; work(); }
        \\test "nested" { for (items) |item| { if (item == 0) return; } try run(); }
        \\test "inner" { const S = struct { fn f(x: bool) void { if (x) return; } }; try S.g(); }
        \\fn helper(x: bool) void { if (x) return; work(); }
        \\fn failing(x: bool) !void { if (x) return; try work(); }
    , "");
}

test "not a skip with a printing errdefer in scope" {
    try expectSkipped(
        \\const std = @import("std");
        \\test "after" { if (skip()) return error.SkipZigTest; errdefer std.debug.print("state", .{}); }
        \\test "frees" { errdefer gpa.free(x); return error.SkipZigTest; }
        \\test "info" { errdefer std.log.info("state", .{}); errdefer std.log.debug("state", .{}); return error.SkipZigTest; }
        \\test "deferred" { defer std.debug.print("state", .{}); return error.SkipZigTest; }
        \\test "ended" { { errdefer std.debug.print("state", .{}); try step(); } return error.SkipZigTest; }
        \\test "inner fn" { errdefer std.debug.print("state", .{}); const S = struct { fn f() !void { return error.SkipZigTest; } }; try S.f(); }
        \\test "other error" { errdefer std.debug.print("state", .{}); return error.OutOfMemory; }
        \\test "called" { errdefer std.debug.print("state", .{}); try requireNetwork(); }
        \\fn print(s: []const u8) void { _ = s; }
        \\test "own print" { errdefer print("state"); return error.SkipZigTest; }
        \\const other = @import("other.zig");
        \\test "other print" { errdefer other.debug.print("state", .{}); return error.SkipZigTest; }
        \\test "var" { errdefer writer.print("state", .{}); return error.SkipZigTest; }
        \\test "made" { errdefer other.make().err("state", .{}); return error.SkipZigTest; }
    , "");
}
