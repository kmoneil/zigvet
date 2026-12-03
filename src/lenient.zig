//! Rule thirty-seven, lenient: a Content-Length or a chunk size read with
//! `parseInt`, which takes more than the digits HTTP allows.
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
//! A chunk size of a chunked body is hex digits alone (RFC 9112 7.1), and
//! `parseInt` with base 16 takes the same `+`, `-0` and `_`, with the same
//! disagreement over where the body ends.
//!
//! Each is known by name, since nothing else in the syntax says what text
//! is: `parseInt` or `parseUnsigned`, called through any namespace, whose
//! text holds a string literal `"content-length"` in any case
//! (`res.header("Content-Length").?`), as a head writes it
//! (`"Content-Length: "`), or a name of a local made from one
//! (`head[at + cl.len .. end]`); or inside an `if` whose condition holds
//! one (`eqlIgnoreCase(name, "content-length")`); or whose result is stored
//! in a name that says it (`content_length`, `.contentLength`), or in a
//! function so named (`fn parseContentLength(v: []const u8)`). A chunk
//! size, read in base 16, the same way: inside an `if` whose condition
//! holds `"transfer-encoding"`, stored in `chunk_size`, or in
//! `fn chunkSize`.
//!
//! Not reported: text the function checks is digits before the call, the
//! same tokens: a `for` over it whose body calls `isDigit` or `isHex`, or
//! compares with `'0'` or `'9'`, or a call with it as an argument whose
//! name says digits or hex (`allDigits(v)`) or that is also passed a set of
//! digits (`std.mem.findNone(u8, v, "0123456789")`); and a call in a test.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const Field = Finding.Lenient.Field;
const types = @import("types.zig");
const Types = types.Types;

/// Appends a finding for every Content-Length or chunk size read with
/// `parseInt` and no check that it is digits first. Everything is
/// allocated with `arena`.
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
        const field = try fieldOf(arena, t.?, node, text, call.ast.params[2], function) orelse continue;
        if (checked(tree, tree.getNodeSource(text), function, tree.firstToken(node))) continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = try hint(arena, tree, text, field),
            .detail = .{ .lenient = .{
                .callee = tree.getNodeSource(call.ast.fn_expr),
                .text = tree.getNodeSource(text),
                .field = field,
            } },
        });
    }
}

/// The fix, written out: a digits check of the text, or of a local made
/// from it when it is not a name.
fn hint(arena: Allocator, tree: *const Ast, text: Node.Index, field: Field) Allocator.Error![]const u8 {
    const digits, const check_digits = switch (field) {
        .content_length => .{ "digits", "if (!std.ascii.isDigit(c)) return error.InvalidContentLength;" },
        .chunk_size => .{ "hex digits", "if (!std.ascii.isHex(c)) return error.InvalidChunkSize;" },
    };
    if (tree.nodeTag(ints.unparen(tree, text)) == .identifier) {
        return arena.print("check that it is {s} alone first: `for ({s}) |c| {s}`, with an empty one refused too", .{ digits, tree.getNodeSource(text), check_digits });
    }
    return arena.print("take it into a local, `v`, and check that it is {s} alone first: `for (v) |c| {s}`, with an empty one refused too", .{ digits, check_digits });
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

/// What the call `call`, in `function`, reads `text` as, by a name that
/// says so: a Content-Length, or a chunk size when `base` is 16. Null for
/// any other text.
fn fieldOf(arena: Allocator, t: Types, call: Node.Index, text: Node.Index, base: Node.Index, function: Node.Index) Allocator.Error!?Field {
    if (try reads(arena, t, call, text, function, .content_length)) return .content_length;
    if (base16(t.tree, base) and try reads(arena, t, call, text, function, .chunk_size)) return .chunk_size;
    return null;
}

/// Whether `base` is written `16`.
fn base16(tree: *const Ast, base: Node.Index) bool {
    const bare = ints.unparen(tree, base);
    return tree.nodeTag(bare) == .number_literal and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(bare)), "16");
}

/// Whether the call `call`, in `function`, reads `text` as `field`: for a
/// Content-Length, its text names the header, or holds a local made from
/// text that does; an `if` around it tests for the header; or the result
/// is stored in a name that says it, or the function is so named. A chunk
/// size has no header of its own, its text being a line of the body, so
/// the header its `if` tests for is Transfer-Encoding.
fn reads(arena: Allocator, t: Types, call: Node.Index, text: Node.Index, function: Node.Index, field: Field) Allocator.Error!bool {
    const tree = t.tree;
    if (field == .content_length and try namedThrough(arena, t, text, header(field))) return true;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(function).node_and_node[0]).?;
    if (proto.name_token) |token| if (says(field, tree.tokenSlice(token))) return true;
    var child = call;
    var up = t.parents[@backingInt(call)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        if (parent == function) return false;
        if (saidAround(tree, parent, child, field)) return true;
    }
    return false;
}

/// Whether `node` holds a string literal naming `name`, a header, or a
/// name of a local made from text that does: `v` of
/// `const v = r.header("Content-Length").?;`, or `cl` of
/// `head[at + cl.len .. end]` with `const cl = "Content-Length: ";`.
fn namedThrough(arena: Allocator, t: Types, node: Node.Index, name: []const u8) Allocator.Error!bool {
    const tree = t.tree;
    if (namesHeader(tree, node, name)) return true;
    var stack: std.ArrayList(Node.Index) = .empty;
    try stack.append(arena, node);
    while (stack.pop()) |n| {
        if (tree.nodeTag(n) == .identifier) {
            if (t.localInit(n)) |init| if (namesHeader(tree, init, name)) return true;
            continue;
        }
        try children.append(arena, tree, n, &stack);
    }
    return false;
}

/// The header whose name, in an `if` around a call, says what it reads.
fn header(field: Field) []const u8 {
    return switch (field) {
        .content_length => "content-length",
        .chunk_size => "transfer-encoding",
    };
}

/// Whether `parent`, around `child`, says `child` is `field`: an `if`
/// whose condition names its header, with `child` its `then` branch; a
/// `switch` prong that names it; or a name `child` is stored in.
fn saidAround(tree: *const Ast, parent: Node.Index, child: Node.Index, field: Field) bool {
    if (tree.fullIf(parent)) |full| {
        return child == full.ast.then_expr and namesHeader(tree, full.ast.cond_expr, header(field));
    }
    if (tree.fullSwitchCase(parent)) |case| {
        if (child != case.ast.target_expr) return false;
        for (case.ast.values) |value| {
            if (namesHeader(tree, value, header(field)) or says(field, tree.getNodeSource(value))) return true;
        }
        return false;
    }
    return says(field, storedIn(tree, parent, child) orelse return false);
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

/// Whether `name`, in any case and with `_` left out, says `field`:
/// `content_length` and `contentLength` a Content-Length; `chunk_size`,
/// `chunkLen` and `chunkedLength` a chunk size.
fn says(field: Field, name: []const u8) bool {
    var squeezed: [64]u8 = undefined;
    var len: usize = 0;
    for (name) |c| {
        if (c == '_') continue;
        if (len == squeezed.len) return false;
        squeezed[len] = std.ascii.toLower(c);
        len += 1;
    }
    const words: []const []const u8 = switch (field) {
        .content_length => &.{"contentlength"},
        .chunk_size => &.{ "chunksize", "chunklen", "chunkedsize", "chunkedlen" },
    };
    for (words) |word| if (std.mem.find(u8, squeezed[0..len], word) != null) return true;
    return false;
}

/// Whether `node` holds a string literal naming the header `name`, in any
/// case, alone or as a head writes it: `"content-length"`,
/// `"Content-Length: "`, `"\r\nContent-Length:"`.
fn namesHeader(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        if (tree.tokenTag(@intCast(token)) != .string_literal) continue;
        if (headerLiteral(tree.tokenSlice(@intCast(token)), name)) return true;
    }
    return false;
}

/// Whether `literal`, a string literal's source, is the header `name` in
/// any case, after a line break (`\r\n` or `\n`) or nothing, and before a
/// colon and spaces, a colon, or nothing.
fn headerLiteral(literal: []const u8, name: []const u8) bool {
    if (literal.len < 2) return false;
    var inner = literal[1 .. literal.len - 1];
    for ([_][]const u8{ "\\r\\n", "\\n" }) |line_break| {
        if (std.mem.startsWith(u8, inner, line_break)) {
            inner = inner[line_break.len..];
            break;
        }
    }
    if (inner.len < name.len or !std.ascii.eqlIgnoreCase(inner[0..name.len], name)) return false;
    const rest = inner[name.len..];
    if (rest.len == 0) return true;
    return rest[0] == ':' and std.mem.trimEnd(u8, rest[1..], " ").len == 0;
}

/// Whether `function`, before the token `before`, checks that `text` (its
/// source) is digits: a `for` over it whose body calls `isDigit` or
/// `isHex`, or compares with `'0'` or `'9'`, or a call with it as an
/// argument whose name says digits or hex or that is also passed a set of
/// digits.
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
/// it whose body calls `isDigit` or `isHex`, or compares with `'0'` or
/// `'9'`, or a call with it as an argument whose name says digits or hex
/// or that is also passed a set of digits (`"0123456789"`,
/// `"0123456789abcdefABCDEF"`).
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
        if (tree.nodeTag(param) == .string_literal and digitSet(source)) digits = true;
    }
    return passed and digits;
}

/// Whether `node` calls `isDigit` or `isHex`, or compares with `'0'` or
/// `'9'`.
fn testsDigits(tree: *const Ast, node: Node.Index) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        const s = tree.tokenSlice(@intCast(token));
        for ([_][]const u8{ "isDigit", "isHex", "'0'", "'9'" }) |word| if (std.mem.eql(u8, s, word)) return true;
    }
    return false;
}

/// Whether `name`, in any case, says digits or hex: `allDigits`, `isHex`.
fn saysDigit(name: []const u8) bool {
    var lower: [64]u8 = undefined;
    if (name.len > lower.len) return false;
    const low = std.ascii.lowerString(&lower, name);
    return std.mem.find(u8, low, "digit") != null or std.mem.find(u8, low, "hex") != null;
}

/// Whether `literal`, a string literal's source, is a set of digits: every
/// decimal digit, and nothing but hex digits (`"0123456789"`,
/// `"0123456789abcdefABCDEF"`).
fn digitSet(literal: []const u8) bool {
    if (literal.len < 2) return false;
    var seen: u10 = 0;
    for (literal[1 .. literal.len - 1]) |c| {
        if (!std.ascii.isHex(c)) return false;
        if (std.ascii.isDigit(c)) seen |= @as(u10, 1) << @intCast(c - '0');
    }
    return seen == std.math.maxInt(u10);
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

test "a chunk size read in base 16, and a Content-Length sliced where its name was found (#332)" {
    try expectLenient(
        \\pub fn chunkSize(body: []const u8) !usize { const end = std.mem.findScalar(u8, body, '\r') orelse return error.Incomplete; return std.fmt.parseInt(usize, body[0..end], 16); }
        \\fn chunkedLength(line: []const u8) !usize { return std.fmt.parseInt(usize, line, 16); }
        \\fn te(res: Response, line: []const u8) !usize { if (res.header("transfer-encoding")) |_| { return std.fmt.parseInt(usize, line, 16); } return 0; }
        \\fn stored(line: []const u8) !usize { const chunk_size = try std.fmt.parseInt(usize, line, 16); return chunk_size; }
        \\pub fn bodyLength(head: []const u8) !?usize { const cl = "Content-Length: "; const at = std.mem.find(u8, head, cl) orelse return null; return try std.fmt.parseInt(usize, head[at + cl.len ..], 10); }
        \\fn prefixed(line: []const u8) !u64 { if (std.ascii.startsWithIgnoreCase(line, "content-length:")) return std.fmt.parseInt(u64, std.mem.trim(u8, line[15..], " "), 10); return 0; }
        \\fn crlf(head: []const u8) !u64 { const at = std.mem.find(u8, head, "\r\nContent-Length: ").?; return std.fmt.parseInt(u64, head[at + "\r\nContent-Length: ".len ..], 10); }
        \\fn nested(v: []const u8) !u64 { const value = std.mem.trim(u8, header("Content-Length").?, " "); return std.fmt.parseInt(u64, std.mem.trim(u8, value, "\t"), 10); }
    ,
        \\1:131 std.fmt.parseInt(body[0..end])
        \\2:52 std.fmt.parseInt(line)
        \\3:99 std.fmt.parseInt(line)
        \\4:61 std.fmt.parseInt(line)
        \\5:147 std.fmt.parseInt(head[at + cl.len ..])
        \\6:106 std.fmt.parseInt(std.mem.trim(u8, line[15..], " "))
        \\7:102 std.fmt.parseInt(head[at + "\r\nContent-Length: ".len ..])
        \\8:105 std.fmt.parseInt(std.mem.trim(u8, value, "\t"))
        \\
    );
}

test "not a lenient chunk size: base 10, the else branch, hex checked first, another header" {
    try expectLenient(
        \\fn decimal(line: []const u8) !usize { const chunk_size = try std.fmt.parseInt(usize, line, 10); return chunk_size; }
        \\fn elsewise(res: Response, line: []const u8) !usize { if (res.header("transfer-encoding")) |_| return 0 else return std.fmt.parseInt(usize, line, 16); }
        \\fn chunkSize(line: []const u8) !usize { for (line) |c| if (!std.ascii.isHex(c)) return error.Invalid; return std.fmt.parseInt(usize, line, 16); }
        \\fn chunkLen(line: []const u8) !usize { if (std.mem.findNone(u8, line, "0123456789abcdefABCDEF") != null) return error.Invalid; return std.fmt.parseInt(usize, line, 16); }
        \\fn chunkedSize(line: []const u8) !usize { if (!allHex(line)) return error.Invalid; return std.fmt.parseInt(usize, line, 16); }
        \\fn notASet(line: []const u8) !u64 { if (std.mem.findNone(u8, line, "0123456789+") != null) return error.Invalid; const content_length = try std.fmt.parseInt(u64, line, 10); return content_length; }
        \\fn otherHeader(head: []const u8) !u64 { const h = "Content-Type: "; const at = std.mem.find(u8, head, h).?; return std.fmt.parseInt(u64, head[at + h.len ..], 10); }
        \\fn longerName(line: []const u8) !u64 { if (std.mem.startsWith(u8, line, "content-length-range:")) return std.fmt.parseInt(u64, line[21..], 10); return 0; }
        \\fn written(w: *Writer, n: u64) !u64 { const line = "Content-Length: {d}\r\n"; try w.print(line, .{n}); return std.fmt.parseInt(u64, w.buffered(), 10); }
        \\fn partSet(line: []const u8) !u64 { if (std.mem.findNone(u8, line, "0123") != null) return error.Invalid; const content_length = try std.fmt.parseInt(u64, line, 10); return content_length; }
    ,
        \\6:141 std.fmt.parseInt(line)
        \\10:134 std.fmt.parseInt(line)
        \\
    );
}
