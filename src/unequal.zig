//! Rule forty-seven, unequal: `expectEqual` of an error and of something
//! that is not one, which fails whatever the two hold.
//!
//!     const want: Error = error.Invalid;
//!     try std.testing.expectEqual(want, parser.failure);
//!
//! `expectEqual` takes both of its arguments as one type, the one Zig
//! finds for the two. For an error and an optional (`failure: ?Error`)
//! that is an error union, `Error!?Error`: the error is the union's error
//! and the optional its payload, so the two differ even when they hold the
//! same error, and the message sends the reader looking for a difference
//! that is not there (#508):
//!
//!     expected error.Invalid, found error.Invalid
//!
//! The same is so for an error and an integer, a slice or a struct, for
//! the two the other way round, and for `expectEqualDeep`.
//!
//! What is reported is `try`, or `return`, of such a call, where the file
//! shows what both arguments are. An error is one written out
//! (`error.Invalid`, `Error.Invalid`), one a `catch` or an `else` captures
//! or a value whose type the file declares as an error set. The other is a
//! value whose type the file writes: a binding's, a field's, or what one of
//! the file's own functions returns, through a `try`. A call that may
//! itself fail gives an error union, and one is compared with an error as
//! it should be: `expectEqual(error.Invalid, parse("x"))`. A call that is
//! not tried is left, since a test of a test helper may want it to fail
//! (`expectError(error.TestExpectedEqual, expectEqual(want, got))`).

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const ints = @import("ints.zig");
const report = @import("report.zig");
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const Finding = report.Finding;

/// How many names, fields and calls are followed to one type.
const deepest = 8;

/// Appends a finding for every `expectEqual` that is given an error and
/// something that is not one. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (call.ast.params.len != 2) continue;
        const name = expectsEqual(t, call.ast.fn_expr) orelse continue;
        if (!isTried(t, node)) continue;
        const first, const second = call.ast.params[0..2].*;
        const err, const other, const of = if (isError(t, first, 0))
            .{ first, second, notError(t, second) orelse continue }
        else if (isError(t, second, 0))
            .{ second, first, notError(t, first) orelse continue }
        else
            continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = try hint(arena, t, err, other, of),
            .detail = .{ .unequal = .{
                .callee = name,
                .err = tree.getNodeSource(err),
                .other = tree.getNodeSource(other),
                .type = tree.getNodeSource(of),
                .both = if (optionalOf(t, of)) |payload| kindOf(t, payload, 0) != .other else false,
            } },
        });
    }
}

/// The fix, written out: for an optional, the error as the optional's own
/// type, or the optional unwrapped. `of` is the type of `other`.
fn hint(arena: Allocator, t: Types, err: Node.Index, other: Node.Index, of: Node.Index) Allocator.Error![]const u8 {
    const tree = t.tree;
    const text = tree.getNodeSource(other);
    const payload = optionalOf(t, of) orelse
        return arena.print("compare `{s}` with a `{s}`, or give `expectError` the error and the error union it is to come from", .{ text, tree.getNodeSource(of) });
    // `try f()` is unwrapped in parentheses.
    const open, const close = if (tree.nodeTag(other) == .@"try") .{ "(", ")" } else .{ "", "" };
    if (kindOf(t, payload, 0) == .other) {
        return arena.print("compare `{s}{s}{s}.?` with a `{s}`, or give `expectError` the error and the error union it is to come from", .{ open, text, close, tree.getNodeSource(payload) });
    }
    if (reaches(t, other, of)) {
        return arena.print("write the error as the optional's type, `@as({s}, {s})`, or unwrap the optional, `{s}{s}{s}.?`, where a null is a mistake of its own", .{ tree.getNodeSource(of), tree.getNodeSource(err), open, text, close });
    }
    return arena.print("unwrap the optional, `{s}{s}{s}.?`, or write the error as its type, `@as(@TypeOf({s}), {s})`, where it may be null", .{ open, text, close, text, tree.getNodeSource(err) });
}

/// The name of std's function `callee` is when it is one that takes its
/// two arguments as one type: by its own name, or another a `const` gives
/// it (`const eq = std.testing.expectEqual;`).
fn expectsEqual(t: Types, callee: Node.Index) ?[]const u8 {
    for ([_][]const u8{ "expectEqual", "expectEqualDeep" }) |name| {
        if (t.namesStd(callee, &.{ "std", "testing", name }, 0)) return name;
    }
    return null;
}

/// Whether what the call `node` gives is handed on as a failure: it is
/// `try`'s or `return`'s.
fn isTried(t: Types, node: Node.Index) bool {
    const parent = t.parents[@backingInt(node)].unwrap() orelse return false;
    return switch (t.tree.nodeTag(parent)) {
        .@"try", .@"return" => true,
        else => false,
    };
}

/// Whether `node` is an error: one written out, one captured, a name given
/// one, or a value of a type that is an error set.
fn isError(t: Types, node: Node.Index, depth: u8) bool {
    const tree = t.tree;
    if (depth > deepest) return false;
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .error_value => return true,
        // `Error.Invalid`, unless it is a field of a value.
        .field_access => if (kindOf(t, tree.nodeData(n).node_and_token[0], 0) == .err) return true,
        .identifier => {
            if (isCaught(t, n)) return true;
            if (t.bindingType(n, 0) == null) return isError(t, givenTo(t, n) orelse return false, depth + 1);
        },
        else => {},
    }
    return kindOf(t, valueType(t, n, 0) orelse return false, 0) == .err;
}

/// The type of `node`, as the file writes it, when no error is a value of
/// it: an optional, an integer, a struct. Null for an error, for what may
/// fail, and where the file does not show it.
fn notError(t: Types, node: Node.Index) ?Node.Index {
    const of = valueType(t, node, 0) orelse return null;
    return switch (kindOf(t, of, 0)) {
        .optional, .other => of,
        .err, .unknown => null,
    };
}

const Kind = enum { err, optional, other, unknown };

/// What the type written `type_expr` is, by the names the file declares.
fn kindOf(t: Types, type_expr: Node.Index, depth: u8) Kind {
    const tree = t.tree;
    const n = named(t, type_expr, depth) orelse return .unknown;
    var buffer: [2]Node.Index = undefined;
    if (tree.fullPtrType(n) != null or tree.fullContainerDecl(&buffer, n) != null) return .other;
    return switch (tree.nodeTag(n)) {
        .optional_type => .optional,
        .error_set_decl, .merge_error_sets => .err,
        .array_type, .array_type_sentinel => .other,
        .identifier => if (syntax.isName(tree, n, "anyerror"))
            .err
        else if (ints.signOfType(tree, n) != .unknown or syntax.isName(tree, n, "bool") or syntax.isName(tree, n, "void"))
            .other
        else
            .unknown,
        else => .unknown,
    };
}

/// What `type_expr` stands for, through the names the file declares:
/// `?Error` for `Failure` of `const Failure = ?Error;`. A name it does not
/// declare is given back as it is.
fn named(t: Types, type_expr: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (depth > deepest) return null;
    const n = ints.unparen(tree, type_expr);
    switch (tree.nodeTag(n)) {
        .identifier => return named(t, t.constInit(n) orelse return n, depth + 1),
        // `Parser.Error`, a set or a type that one of the file's holds.
        .field_access => {
            const of, const name = tree.nodeData(n).node_and_token;
            const container = containerOf(t, of) orelse return null;
            const decl = t.member(container, .variable, tree.tokenSlice(name)) orelse return null;
            return named(t, tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return null, depth + 1);
        },
        else => return n,
    }
}

/// The struct or union that `type_expr` names, one a function declares in
/// its body too.
fn containerOf(t: Types, type_expr: Node.Index) ?Node.Index {
    const n = ints.unparen(t.tree, type_expr);
    const at = if (t.tree.nodeTag(n) == .identifier) t.constInit(n) orelse n else n;
    var buffer: [2]Node.Index = undefined;
    return if (t.tree.fullContainerDecl(&buffer, at) != null) at else t.containerOf(at, 0);
}

/// `E` of the type written `?E`, or of a name for it.
fn optionalOf(t: Types, type_expr: Node.Index) ?Node.Index {
    const n = named(t, type_expr, 0) orelse return null;
    return if (t.tree.nodeTag(n) == .optional_type) t.tree.nodeData(n).node else null;
}

/// The type of `node` as the file writes it, through the locals, fields and
/// functions it declares. Null for an error union, which a call gives that
/// may fail and is not tried.
fn valueType(t: Types, node: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (depth > deepest) return null;
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .identifier => return t.bindingType(n, 0) orelse valueType(t, givenTo(t, n) orelse return null, depth + 1),
        .field_access => {
            const lhs, const field = tree.nodeData(n).node_and_token;
            const name = tree.tokenSlice(field);
            // `held.failure`, a variable of a struct that holds them.
            if (containerOf(t, lhs)) |holder| {
                return tree.fullVarDecl(t.member(holder, .variable, name) orelse return null).?.ast.type_node.unwrap();
            }
            const outer = valueType(t, lhs, depth + 1) orelse return null;
            return t.fieldTypeOf(containerOf(t, types.pointee(tree, outer) orelse outer) orelse return null, name);
        },
        .unwrap_optional => return optionalOf(t, valueType(t, tree.nodeData(n).node_and_token[0], depth + 1) orelse return null),
        .deref => return types.pointee(tree, valueType(t, tree.nodeData(n).node, depth + 1) orelse return null),
        .array_access => return types.elementOf(tree, valueType(t, tree.nodeData(n).node_and_node[0], depth + 1) orelse return null),
        .@"try" => return returnType(t, tree.nodeData(n).node, true),
        .call, .call_comma, .call_one, .call_one_comma => return returnType(t, n, false),
        .builtin_call_two, .builtin_call_two_comma => {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "@as")) return null;
            return tree.nodeData(n).opt_node_and_opt_node[0].unwrap();
        },
        else => return null,
    }
}

/// What the name `use` is given where it is declared: a local, or a `const`
/// of a container around it.
fn givenTo(t: Types, use: Node.Index) ?Node.Index {
    return t.localInit(use) orelse t.constInit(use);
}

/// What the function of the file that `node` calls is declared to return,
/// without its errors when it is `tried`, and null when it is not and may
/// give one.
fn returnType(t: Types, node: Node.Index, tried: bool) ?Node.Index {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    const fn_decl, _ = t.callee(call.ast.fn_expr) orelse return null;
    if (!tried and types.canFail(tree, fn_decl)) return null;
    return types.returned(tree, fn_decl);
}

/// Whether the name `use` is an error that a `catch` or the `else` of an
/// `if` or a `while` around it captures.
fn isCaught(t: Types, use: Node.Index) bool {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var child = use;
    var up = t.parents[@backingInt(use)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        const captured: ?Ast.TokenIndex = switch (tree.nodeTag(parent)) {
            .@"catch" => if (tree.nodeData(parent).node_and_node[1] == child) caughtBy(tree, parent) else null,
            .@"if" => if (tree.fullIf(parent).?.ast.else_expr == child.toOptional()) tree.fullIf(parent).?.error_token else null,
            .@"while" => if (tree.fullWhile(parent).?.ast.else_expr == child.toOptional()) tree.fullWhile(parent).?.error_token else null,
            .fn_decl, .test_decl => return false,
            else => null,
        };
        if (captured) |token| if (std.mem.eql(u8, tree.tokenSlice(token), name)) return true;
    }
    return false;
}

/// The name the `catch` at `node` gives what it caught: `err` of
/// `catch |err|`.
fn caughtBy(tree: *const Ast, node: Node.Index) ?Ast.TokenIndex {
    const pipe = tree.nodeMainToken(node) + 1;
    return if (tree.tokenTag(pipe) == .pipe) pipe + 1 else null;
}

/// Whether the type written `of` says the same where `use` is: `?E` with
/// `E` a name that both places see declared as one thing, or `anyerror`.
fn reaches(t: Types, use: Node.Index, of: Node.Index) bool {
    const tree = t.tree;
    const n = ints.unparen(tree, of);
    const inner = if (tree.nodeTag(n) == .optional_type) ints.unparen(tree, tree.nodeData(n).node) else n;
    if (tree.nodeTag(inner) != .identifier) return false;
    const name = tree.tokenSlice(tree.nodeMainToken(inner));
    if (std.mem.eql(u8, name, "anyerror")) return true;
    const declared = t.declaredVariable(inner, name) orelse return false;
    return t.declaredVariable(use, name) == declared;
}

fn expectUnequal(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree: Ast = try .parse(arena, source, .{});
    try std.testing.expectEqual(0, tree.errors.len);
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena, try .init(arena, &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (findings.items) |finding| {
        const u = finding.detail.unequal;
        try out.writer.print("{d}: {s} {s}, {s}: {s}{s}\n", .{ report.location(source, finding.offset).line + 1, u.callee, u.err, u.other, u.type, if (u.both) ", both" else "" });
    }
    try @import("expect.zig").findings(@src(), expected, out.written());
}

/// What the tests below compare.
const compared =
    \\const std = @import("std");
    \\const testing = std.testing;
    \\const expectEqual = testing.expectEqual;
    \\const Error = error{ Invalid, Truncated };
    \\const Failure = ?Error;
    \\const Parser = struct {
    \\    const Own = error{Stopped};
    \\    failure: ?Error = null, any: ?anyerror = null, code: ?u16 = null, count: u32 = 0, err: Error = error.Invalid, stopped: ?Own = null, named: Failure = null, all: []const ?Error = &.{},
    \\    fn last(p: *const Parser) ?Error { return p.failure; }
    \\    fn tried(p: *const Parser) !?Error { return p.failure; }
    \\    fn run(p: *Parser) Error!u32 { return p.err; }
    \\};
    \\fn parse(_: []const u8) Parser { return .{}; }
    \\
;

test "an error and an optional of one, either way round (#508)" {
    try expectUnequal(compared ++
        \\test "a" { const want: Error = error.Invalid; const p = parse("x"); try std.testing.expectEqual(want, p.failure); }
        \\test "b" { const p = parse("x"); try testing.expectEqual(p.last(), error.Invalid); }
        \\test "c" { const p = parse("x"); return expectEqual(error.Invalid, p.any); }
        \\test "d" { const p = parse("x"); try testing.expectEqualDeep(Error.Invalid, try p.tried()); }
        \\test "e" { const eq = std.testing.expectEqual; const p = parse("x"); try eq((error.Stopped), p.stopped); }
    ,
        \\14: expectEqual want, p.failure: ?Error, both
        \\15: expectEqual error.Invalid, p.last(): ?Error, both
        \\16: expectEqual error.Invalid, p.any: ?anyerror, both
        \\17: expectEqualDeep Error.Invalid, try p.tried(): ?Error, both
        \\18: expectEqual (error.Stopped), p.stopped: ?Own, both
        \\
    );
}

test "an error captured, named, of a field or of a set in a type" {
    try expectUnequal(compared ++
        \\test "a" { var p = parse("x"); _ = p.run() catch |err| try expectEqual(p.failure, err); }
        \\test "b" { var p = parse("x"); if (p.run()) |_| {} else |err| { try expectEqual(err, p.failure); } }
        \\test "c" { var p = parse("x"); while (p.run()) |_| {} else |err| try expectEqual(err, p.failure); }
        \\test "e" { const want = error.Invalid; const p = parse("x"); try expectEqual(want, p.failure); }
        \\test "f" { const p = parse("x"); try expectEqual(p.err, p.failure); }
        \\test "g" { const p = parse("x"); try expectEqual(Parser.Own.Stopped, p.stopped); }
        \\test "h" { const p = parse("x"); try expectEqual(@as(Error || Parser.Own, error.Stopped), p.stopped); }
    ,
        \\14: expectEqual err, p.failure: ?Error, both
        \\15: expectEqual err, p.failure: ?Error, both
        \\16: expectEqual err, p.failure: ?Error, both
        \\17: expectEqual want, p.failure: ?Error, both
        \\18: expectEqual p.err, p.failure: ?Error, both
        \\19: expectEqual Parser.Own.Stopped, p.stopped: ?Own, both
        \\20: expectEqual @as(Error || Parser.Own, error.Stopped), p.stopped: ?Own, both
        \\
    );
}

test "an optional by another name, in a slice, behind a pointer, in a struct of the test or of variables" {
    try expectUnequal(compared ++
        \\test "a" { const p = parse("x"); try expectEqual(error.Invalid, p.named); }
        \\test "b" { const p = parse("x"); try expectEqual(error.Invalid, p.all[0]); }
        \\test "c" { var p = parse("x"); const at: *?Error = &p.failure; try expectEqual(error.Invalid, at.*); }
        \\test "d" { const Held = struct { err: ?anyerror = null }; var held: Held = .{}; try expectEqual(error.Invalid, held.err); }
        \\const seen = struct { var err: ?anyerror = null; var untyped = parse("x"); };
        \\test "e" { try expectEqual(error.Invalid, seen.err); }
        \\test "f" { const p: ??Parser = parse("x"); try expectEqual(error.Invalid, p.?.?.failure); }
    ,
        \\14: expectEqual error.Invalid, p.named: Failure, both
        \\15: expectEqual error.Invalid, p.all[0]: ?Error, both
        \\16: expectEqual error.Invalid, at.*: ?Error, both
        \\17: expectEqual error.Invalid, held.err: ?anyerror, both
        \\19: expectEqual error.Invalid, seen.err: ?anyerror, both
        \\20: expectEqual error.Invalid, p.?.?.failure: ?Error, both
        \\
    );
}

test "an error and what holds none: an integer, a bool, a slice, an array, a struct, an optional of one" {
    try expectUnequal(compared ++
        \\test "a" { const p = parse("x"); try expectEqual(error.Invalid, p.count); }
        \\test "b" { const p = parse("x"); try expectEqual(p.code, error.Invalid); }
        \\test "c" { const got: bool = go(); try expectEqual(error.Invalid, got); }
        \\test "d" { const got: []const u8 = go(); try expectEqual(error.Invalid, got); }
        \\test "e" { const got: [2]u8 = go(); try expectEqual(error.Invalid, got); }
        \\test "f" { try expectEqual(error.Invalid, parse("x")); }
    ,
        \\14: expectEqual error.Invalid, p.count: u32
        \\15: expectEqual error.Invalid, p.code: ?u16
        \\16: expectEqual error.Invalid, got: bool
        \\17: expectEqual error.Invalid, got: []const u8
        \\18: expectEqual error.Invalid, got: [2]u8
        \\19: expectEqual error.Invalid, parse("x"): Parser
        \\
    );
}

test "not reported: two errors, two optionals, one unwrapped, an error union, a null" {
    try expectUnequal(compared ++
        \\test "a" { const p = parse("x"); try expectEqual(error.Invalid, p.failure.?); }
        \\test "b" { const p = parse("x"); try expectEqual(@as(?Error, error.Invalid), p.failure); }
        \\test "c" { const p = parse("x"); try expectEqual(@as(@TypeOf(p.stopped), error.Stopped), p.stopped); }
        \\test "d" { var p = parse("x"); try expectEqual(error.Invalid, p.run()); }
        \\test "e" { const p = parse("x"); try expectEqual(error.Invalid, p.tried()); }
        \\test "f" { const p = parse("x"); try expectEqual(error.Invalid, p.err); }
        \\test "g" { const got: Error!u32 = 1; try expectEqual(error.Invalid, got); }
        \\test "h" { const p = parse("x"); try expectEqual(null, p.failure); try expectEqual(1, p.code); }
        \\test "i" { const p = parse("x"); if (p.failure) |err| try expectEqual(error.Invalid, err); }
        \\test "j" { var p = parse("x"); _ = p.run() catch |err| { const code: u16 = 1; try expectEqual(code, p.code); return err; }; }
        \\test "k" { var p = parse("x"); if (p.run()) |_| { const err: u16 = 1; try expectEqual(err, p.code); } else |err| return err; }
    , "");
}

test "not reported: a type the file does not show, another expectEqual, one meant to fail" {
    try expectUnequal(compared ++
        \\const other = @import("other.zig");
        \\fn of(comptime T: type, got: T) !void { try expectEqual(error.Invalid, got); }
        \\test "a" { const got: other.Failure = go(); try expectEqual(error.Invalid, got); }
        \\test "b" { try expectEqual(error.Invalid, other.last()); }
        \\test "c" { const p = parse("x"); try other.expectEqual(error.Invalid, p.failure); }
        \\test "d" { const p = parse("x"); try testing.expectError(error.TestExpectedEqual, expectEqual(error.Invalid, p.failure)); }
        \\test "e" { const p = parse("x"); try testing.expectEqualSlices(error.Invalid, p.failure); try expectEqual(error.Invalid, p.failure, 1); }
        \\test "f" { try expectEqual(error.Invalid, seen); }
        \\const seen = seen;
    , "");
    try expectUnequal(
        \\const std = @import("std");
        \\fn expectEqual(_: anytype, _: anytype) !void {}
        \\test "own" { const got: ?anyerror = null; try expectEqual(error.Invalid, got); }
    , "");
}

test "the hint compiles where it is: a type both places name, else @TypeOf; `try` in parentheses" {
    const code = compared ++
        \\test "a" { const p = parse("x"); try expectEqual(error.Invalid, p.failure); }
        \\test "b" { const p = parse("x"); try expectEqual(error.Invalid, try p.tried()); }
        \\test "c" { const p = parse("x"); try expectEqual(error.Stopped, p.stopped); }
        \\test "d" { const p = parse("x"); try expectEqual(error.Invalid, p.any); }
        \\test "e" { const p = parse("x"); try expectEqual(error.Invalid, p.code); }
        \\test "f" { const p = parse("x"); try expectEqual(error.Invalid, p.count); }
    ;
    const hints = [_][]const u8{
        "write the error as the optional's type, `@as(?Error, error.Invalid)`, or unwrap the optional, `p.failure.?`,",
        "write the error as the optional's type, `@as(?Error, error.Invalid)`, or unwrap the optional, `(try p.tried()).?`,",
        "unwrap the optional, `p.stopped.?`, or write the error as its type, `@as(@TypeOf(p.stopped), error.Stopped)`,",
        "write the error as the optional's type, `@as(?anyerror, error.Invalid)`, or unwrap the optional, `p.any.?`,",
        "compare `p.code.?` with a `u16`,",
        "compare `p.count` with a `u32`,",
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree: Ast = try .parse(arena, code, .{});
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena, try .init(arena, &tree), &findings);
    try std.testing.expectEqual(hints.len, findings.items.len);
    for (hints, findings.items) |expected, finding| try std.testing.expectStringStartsWith(finding.hint, expected);
}
