//! Rule thirty-seven, lenient: a Content-Length read with `parseInt`, which
//! takes more than the digits HTTP allows.
//!
//!     } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
//!         head.content_length = std.fmt.parseInt(u64, value, 10) catch
//!             return error.InvalidContentLength;
//!
//! `std.fmt.parseInt` with base 10 takes a leading `+`, `-` before zero
//! (`-0` is 0, even into an unsigned type) and `_` between digits, so
//! `+5`, `0_5` and `5` are all 5. RFC 9110 has Content-Length as
//! `1*DIGIT`, and RFC 9112 makes a recipient refuse any other as framing
//! it cannot trust. A proxy in front that refuses `+5`, or reads `0_5` as
//! 0, and a server behind it that reads 5, frame the same bytes as
//! different messages: request smuggling.
//!
//! A Content-Length is known by name, since nothing else in the syntax
//! says what text is: `parseInt` or `parseUnsigned`, called through any
//! namespace, whose text holds a string literal `"content-length"` in
//! any case (`res.header("Content-Length").?`), or is a local made from
//! one; or inside an `if` whose condition holds one
//! (`eqlIgnoreCase(name, "content-length")`); or whose result is stored
//! in a name that says it (`content_length`, `.contentLength`), or in a
//! function so named (`fn parseContentLength(v: []const u8)`).
//!
//! Not reported: text the function checks is digits before the call, the
//! same tokens: a `for` over it whose body calls `isDigit` or compares
//! with `'0'` or `'9'`, or a call with it as an argument whose name says
//! digits (`allDigits(v)`) or that is also passed `"0123456789"`
//! (`std.mem.findNone(u8, v, "0123456789")`); and a call in a test.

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

/// Appends a finding for every Content-Length read with `parseInt` and no
/// check that it is digits first. Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var t: ?Types = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const name = lastName(tree, call.ast.fn_expr) orelse continue;
        if (!std.mem.eql(u8, name, "parseInt") and !std.mem.eql(u8, name, "parseUnsigned")) continue;
        if (call.ast.params.len != 3) continue;
        const text = call.ast.params[1];
        if (t == null) t = try .init(arena, tree);
        const function = enclosingFn(t.?, node) orelse continue;
        if (!contentLength(t.?, node, text, function)) continue;
        if (checked(tree, tree.getNodeSource(text), function, tree.firstToken(node))) continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = try hint(arena, tree, text),
            .detail = .{ .lenient = .{
                .callee = tree.getNodeSource(call.ast.fn_expr),
                .text = tree.getNodeSource(text),
            } },
        });
    }
}

/// The fix, written out: a digits check of the text, or of a local made
/// from it when it is not a name.
fn hint(arena: Allocator, tree: *const Ast, text: Node.Index) Allocator.Error![]const u8 {
    const check_digits = "if (!std.ascii.isDigit(c)) return error.InvalidContentLength;";
    if (tree.nodeTag(ints.unparen(tree, text)) == .identifier) {
        return arena.print("check that it is digits alone first: `for ({s}) |c| {s}`, with an empty one refused too", .{ tree.getNodeSource(text), check_digits });
    }
    return arena.print("take it into a local, `v`, and check that it is digits alone first: `for (v) |c| {s}`, with an empty one refused too", .{check_digits});
}

/// `name` or the last name of `a.b.name`.
fn lastName(tree: *const Ast, node: Node.Index) ?[]const u8 {
    return switch (tree.nodeTag(node)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(node)),
        .field_access => tree.tokenSlice(tree.nodeData(node).node_and_token[1]),
        else => null,
    };
}

/// The function `node` is in; null in a test, or outside any function.
fn enclosingFn(t: Types, node: Node.Index) ?Node.Index {
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        switch (t.tree.nodeTag(parent)) {
            .fn_decl => return parent,
            .test_decl => return null,
            else => {},
        }
    }
    return null;
}

/// Whether the call `call`, in `function`, reads `text` as a
/// Content-Length: its text names it, or a local made from text that does;
/// an `if` around it tests for it; or the result is stored in a name that
/// says it, or the function is so named.
fn contentLength(t: Types, call: Node.Index, text: Node.Index, function: Node.Index) bool {
    const tree = t.tree;
    if (namesHeader(tree, text)) return true;
    const bare = ints.unparen(tree, text);
    if (tree.nodeTag(bare) == .identifier) {
        if (t.localInit(bare)) |init| if (namesHeader(tree, init)) return true;
    }
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(function).node_and_node[0]).?;
    if (proto.name_token) |token| if (saysContentLength(tree.tokenSlice(token))) return true;
    var child = call;
    var up = t.parents[@backingInt(call)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        if (parent == function) return false;
        if (saidAround(tree, parent, child)) return true;
    }
    return false;
}

/// Whether `parent`, around `child`, says `child` is a Content-Length: an
/// `if` whose condition names it, with `child` its `then` branch; a
/// `switch` prong that names it; or a name `child` is stored in.
fn saidAround(tree: *const Ast, parent: Node.Index, child: Node.Index) bool {
    if (tree.fullIf(parent)) |full| {
        return child == full.ast.then_expr and namesHeader(tree, full.ast.cond_expr);
    }
    if (tree.fullSwitchCase(parent)) |case| {
        if (child != case.ast.target_expr) return false;
        for (case.ast.values) |value| {
            if (namesHeader(tree, value) or saysContentLength(tree.getNodeSource(value))) return true;
        }
        return false;
    }
    return saysContentLength(storedIn(tree, parent, child) orelse return false);
}

/// The name a statement or field `parent` stores `child` in: `x` of
/// `x = child` or `a.x = child`, of `const x = child;`, or of `.x = child`
/// in a struct literal.
fn storedIn(tree: *const Ast, parent: Node.Index, child: Node.Index) ?[]const u8 {
    switch (tree.nodeTag(parent)) {
        .assign => {
            const lhs, const rhs = tree.nodeData(parent).node_and_node;
            if (rhs != child) return null;
            return lastName(tree, lhs);
        },
        .simple_var_decl, .local_var_decl, .aligned_var_decl, .global_var_decl => {
            const decl = tree.fullVarDecl(parent).?;
            if (decl.ast.init_node.unwrap() != child) return null;
            return tree.tokenSlice(decl.ast.mut_token + 1);
        },
        else => {},
    }
    // `.content_length = child` in a struct literal: the field's name is
    // two tokens before its value.
    const first = tree.firstToken(child);
    if (first >= 3 and tree.tokenTag(first - 1) == .equal and tree.tokenTag(first - 2) == .identifier and tree.tokenTag(first - 3) == .period) {
        return tree.tokenSlice(first - 2);
    }
    return null;
}

/// Whether `name`, in any case and with `_` left out, holds
/// "contentlength": `content_length`, `contentLength`.
fn saysContentLength(name: []const u8) bool {
    var squeezed: [64]u8 = undefined;
    var len: usize = 0;
    for (name) |c| {
        if (c == '_') continue;
        if (len == squeezed.len) return false;
        squeezed[len] = std.ascii.toLower(c);
        len += 1;
    }
    return std.mem.find(u8, squeezed[0..len], "contentlength") != null;
}

/// Whether `node` holds a string literal "content-length", in any case.
fn namesHeader(tree: *const Ast, node: Node.Index) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        if (tree.tokenTag(@intCast(token)) != .string_literal) continue;
        if (std.ascii.eqlIgnoreCase(tree.tokenSlice(@intCast(token)), "\"content-length\"")) return true;
    }
    return false;
}

/// Whether `function`, before the token `before`, checks that `text` (its
/// source) is digits: a `for` over it whose body calls `isDigit` or
/// compares with `'0'` or `'9'`, or a call with it as an argument whose
/// name says digits or that is also passed "0123456789".
fn checked(tree: *const Ast, text: []const u8, function: Node.Index, before: Ast.TokenIndex) bool {
    const body = tree.nodeData(function).node_and_node[1];
    for (0..tree.nodes.len) |n| {
        const node: Node.Index = @fromBackingInt(@intCast(n));
        if (tree.firstToken(node) < tree.firstToken(body) or tree.firstToken(node) >= before) continue;
        if (checksDigits(tree, node, text)) return true;
    }
    return false;
}

/// Whether `node` checks that `text` (its source) is digits: a `for` over
/// it whose body calls `isDigit` or compares with `'0'` or `'9'`, or a call
/// with it as an argument whose name says digits or that is also passed
/// "0123456789".
fn checksDigits(tree: *const Ast, node: Node.Index, text: []const u8) bool {
    if (tree.fullFor(node)) |loop| {
        for (loop.ast.inputs) |input| {
            if (std.mem.eql(u8, tree.getNodeSource(input), text) and testsDigits(tree, loop.ast.then_expr)) return true;
        }
        return false;
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return false;
    var passed = false;
    var digits = if (lastName(tree, call.ast.fn_expr)) |name| saysDigit(name) else false;
    for (call.ast.params) |param| {
        const source = tree.getNodeSource(param);
        if (std.mem.eql(u8, source, text)) passed = true;
        if (tree.nodeTag(param) == .string_literal and std.mem.eql(u8, source, "\"0123456789\"")) digits = true;
    }
    return passed and digits;
}

/// Whether `node` calls `isDigit` or compares with `'0'` or `'9'`.
fn testsDigits(tree: *const Ast, node: Node.Index) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        const s = tree.tokenSlice(@intCast(token));
        if (std.mem.eql(u8, s, "isDigit") or std.mem.eql(u8, s, "'0'") or std.mem.eql(u8, s, "'9'")) return true;
    }
    return false;
}

fn saysDigit(name: []const u8) bool {
    var lower: [64]u8 = undefined;
    if (name.len > lower.len) return false;
    return std.mem.find(u8, std.ascii.lowerString(&lower, name), "digit") != null;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col callee(text)`, in source order.
fn expectLenient(source: [:0]const u8, expected: []const u8) !void {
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
        const l = finding.detail.lenient;
        try out.writer.print("{d}:{d} {s}({s})\n", .{ loc.line + 1, loc.column + 1, l.callee, l.text });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a Content-Length read with parseInt and no digits check (#312)" {
    try expectLenient(
        \\pub fn contentLength(value: []const u8) ?u64 { return std.fmt.parseInt(u64, value, 10) catch null; }
        \\fn header(h: *Head, name: []const u8, value: []const u8) !void {
        \\    if (std.ascii.eqlIgnoreCase(name, "content-type")) {
        \\        h.content_type = value;
        \\    } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
        \\        h.length = std.fmt.parseInt(u64, value, 10) catch return error.Invalid;
        \\    }
        \\}
        \\fn asked(r: Response) !usize { return std.fmt.parseUnsigned(usize, r.header("Content-Length") orelse return 0, 10); }
        \\fn local(r: Response) !usize { const v = r.header("CONTENT-LENGTH").?; return parseInt(usize, v, 10); }
        \\fn stored(t: []const u8) !Head { return .{ .content_length = try std.fmt.parseInt(u64, t, 10) }; }
        \\fn assigned(h: *Head, t: []const u8) !void { h.contentLength = try std.fmt.parseInt(u64, t, 10); }
        \\fn declared(t: []const u8) !u64 { const content_length = try std.fmt.parseInt(u64, t, 10); return content_length; }
        \\fn prong(f: Field, t: []const u8) !u64 { return switch (f) { .content_length => try std.fmt.parseInt(u64, t, 10), else => 0 }; }
    ,
        \\1:55 std.fmt.parseInt(value)
        \\6:20 std.fmt.parseInt(value)
        \\9:39 std.fmt.parseUnsigned(r.header("Content-Length") orelse return 0)
        \\10:79 parseInt(v)
        \\11:66 std.fmt.parseInt(t)
        \\12:68 std.fmt.parseInt(t)
        \\13:62 std.fmt.parseInt(t)
        \\14:85 std.fmt.parseInt(t)
        \\
    );
}

test "not a lenient Content-Length: digits checked first, another header, the else branch, a test" {
    try expectLenient(
        \\fn loop(v: []const u8) !u64 { for (v) |c| if (!std.ascii.isDigit(c)) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn range(v: []const u8) !u64 { for (v) |c| if (c < '0' or c > '9') return error.Invalid; return contentLength(v); }
        \\fn contentLength(v: []const u8) !u64 { if (std.mem.findNone(u8, v, "0123456789") != null) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn parseContentLength(v: []const u8) !u64 { if (!allDigits(v)) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn other(r: Response) !u32 { return std.fmt.parseInt(u32, r.header("Max-Forwards") orelse "0", 10); }
        \\fn elsewise(name: []const u8, v: []const u8) !u64 { if (std.ascii.eqlIgnoreCase(name, "content-length")) return 0 else return std.fmt.parseInt(u64, v, 10); }
        \\fn after(v: []const u8) !u64 { const content_length = try std.fmt.parseInt(u64, v, 10); for (v) |c| if (!std.ascii.isDigit(c)) return error.Invalid; return content_length; }
        \\fn otherText(name: []const u8, v: []const u8, w: []const u8) !u64 { if (std.ascii.eqlIgnoreCase(name, "content-length")) { for (w) |c| _ = c; return std.fmt.parseInt(u64, v, 10); } return 0; }
        \\fn otherLoop(v: []const u8, w: []const u8) !u64 { for (w) |c| if (!std.ascii.isDigit(c)) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
        \\fn otherHelper(v: []const u8, w: []const u8) !u64 { if (!allDigits(w)) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
        \\test "a test's" { _ = try std.fmt.parseInt(u64, r.header("content-length").?, 10); }
    ,
        \\7:59 std.fmt.parseInt(v)
        \\8:150 std.fmt.parseInt(v)
        \\9:139 std.fmt.parseInt(v)
        \\10:121 std.fmt.parseInt(v)
        \\
    );
}
