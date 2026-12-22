//! How deep a file nests, measured on its tokens before it is parsed
//! (#448). The standard library's parser is recursive, and so are the
//! rules' walks over the tree it makes: a file that nests a few thousand
//! deep overflows the stack in one or the other, and the run ends in a
//! segmentation fault with no word of which file it was. zigvet reads
//! code it did not write, so it looks first.
//!
//! A tree is deep where brackets nest, and also where nothing closes: a
//! run of prefix operators (`----x`), one expression of thousands of
//! terms (`x + x + ...` leans left, a level for each), a chain of
//! `.a.a.a` or of `else if`. So what is counted is everything open at
//! once: each bracket still open, and with it each operator and keyword
//! since the last `,` or `;`, or the last `}` that ended a statement, at
//! every level still open. Names and literals are leaves and count for
//! nothing. It is one pass over the tokens with no recursion, and where it
//! cannot tell (a file that does not parse) it counts more, not less.
//!
//! An open bracket counts for four, as it costs the parser about four
//! times the stack an operator does. Measured with a Debug build on an 8
//! MB stack (macOS arm64), which is where the stack runs out first, the
//! shapes that cost most for what they count are a chain of error unions
//! (`E!E!E!u8`, 6,000 deep before the crash, counting 6,000), nested
//! parentheses (1,600 deep, counting 6,400) and `if (x) (if (x) (...`
//! (1,250 deep, counting 7,500). The limit is under half of the least of
//! them, and a ReleaseSafe build has over three times the limit to
//! spare. Of the corpus's 8,876 files the deepest counts 540, a command
//! line read by one chain of 180 `else if`, and 8,836 count 100 or less.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Token = std.zig.Token;

/// How much a file may have open at once and still be read: under half
/// of what a Debug build's stack holds, and over four times the most any
/// file of the corpus has.
pub const limit = 2_500;

/// What an open bracket counts for, where an operator or a keyword counts
/// for one.
pub const bracket = 4;

/// A file's tree, or where the file has more open than `limit`, as a
/// byte offset.
pub const Parsed = union(enum) { tree: Ast, too_deep: usize };

/// `Ast.parse` for a file zigvet did not write: one that is too deep is
/// not parsed. The measure is taken on the tokens as they are made for
/// the parser, so it reads what the parser will and costs no second pass.
pub fn parse(gpa: Allocator, source: [:0]const u8) Allocator.Error!Parsed {
    var tokens: Ast.TokenList = .empty;
    defer tokens.deinit(gpa);
    // The standard library's own estimate, eight bytes to a token.
    try tokens.ensureTotalCapacity(gpa, source.len / 8);
    var measure: Measure(limit) = .{};
    var tokenizer: std.zig.Tokenizer = .init(source);
    while (true) {
        const token = tokenizer.next();
        try tokens.append(gpa, .{ .tag = token.tag, .start = @intCast(token.loc.start) });
        if (token.tag == .eof) break;
        if (!measure.take(token.tag)) return .{ .too_deep = token.loc.start };
    }
    var slice = tokens.toOwnedSlice();
    errdefer slice.deinit(gpa);
    return .{ .tree = try Ast.parseTokens(gpa, source, slice, .{}) };
}

/// Where `source` has more open than `limit`, as a byte offset. Null for
/// a file that stays under it, as every file anyone wrote does.
fn tooDeep(source: [:0]const u8) ?usize {
    return past(limit, source);
}

fn past(comptime bound: u32, source: [:0]const u8) ?usize {
    var measure: Measure(bound) = .{};
    var tokenizer: std.zig.Tokenizer = .init(source);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return null;
        if (!measure.take(token.tag)) return token.loc.start;
    }
}

/// A bracket still open, and what was open before it at its level.
const Open = struct { run: u32, tag: Token.Tag };

/// What a file has open, token by token, up to `bound`.
fn Measure(comptime bound: u32) type {
    return struct {
        /// The brackets open. Each counts for `bracket`, so `bound` is
        /// passed before there is one too many.
        saved: [bound / bracket + 1]Open = undefined,
        depth: usize = 0,
        /// What the open brackets count for, with what each interrupted.
        open: u32 = 0,
        /// What is open since the last separator, at this level.
        run: u32 = 0,
        previous: Token.Tag = .eof,
        /// Between the pipes of a capture, `|a, b|`, where a comma ends
        /// nothing: `for (a, b) |x, y| for (a, b) |x, y| ...` nests.
        capturing: bool = false,

        const M = @This();

        /// Takes the next token. False when more is open than `bound`.
        fn take(m: *M, tag: Token.Tag) bool {
            m.separate(tag);
            switch (tag) {
                .l_brace, .l_paren, .l_bracket => m.push(tag),
                .r_brace, .r_paren, .r_bracket => m.pop(tag),
                else => m.run += @intFromBool(counts(tag)),
            }
            m.previous = tag;
            return m.open + m.run <= bound;
        }

        /// Ends the run where `tag` shows that what was open at this
        /// level is done with: a separator, or a new start after a `}`.
        fn separate(m: *M, tag: Token.Tag) void {
            if (tag == .pipe) {
                m.capturing = !m.capturing and capturesAfter(m.previous);
            } else if (m.capturing and tag != .identifier and tag != .asterisk and tag != .comma) {
                // Not a capture after all: `(a) | b`.
                m.capturing = false;
            }
            const ends = switch (tag) {
                .semicolon => true,
                .comma => !m.capturing,
                else => m.previous == .r_brace and startsAnew(tag),
            };
            if (ends) m.run = 0;
        }

        fn push(m: *M, tag: Token.Tag) void {
            m.saved[m.depth] = .{ .run = m.run, .tag = tag };
            m.depth += 1;
            m.open += m.run + bracket;
            m.run = 0;
        }

        /// Closes the innermost bracket, if `tag` is its kind. One of
        /// another kind is a parse error, and to close on it would let
        /// `{{{{ ]]]] ;` repeated nest for ever with nothing open here.
        fn pop(m: *M, tag: Token.Tag) void {
            if (m.depth == 0 or closerOf(m.saved[m.depth - 1].tag) != tag) return;
            m.depth -= 1;
            m.run = m.saved[m.depth].run;
            m.open -= m.run + bracket;
            // A call or an index is a level over what it follows, so
            // `x()()()` nests. Braces closed are over nothing.
            if (tag != .r_brace) m.run += 1;
        }
    };
}

fn closerOf(tag: Token.Tag) Token.Tag {
    return switch (tag) {
        .l_brace => .r_brace,
        .l_paren => .r_paren,
        else => .r_bracket,
    };
}

/// Whether a token is a level of its own while what follows it is read:
/// an operator, a keyword, a `.` or a `:`. Not a name or a literal, which
/// are leaves, and not a separator.
fn counts(tag: Token.Tag) bool {
    return switch (tag) {
        .identifier, .builtin, .string_literal, .char_literal, .number_literal => false,
        // One node in the tree however many lines, and no code.
        .multiline_string_literal_line, .doc_comment, .container_doc_comment => false,
        .comma, .semicolon, .eof => false,
        else => true,
    };
}

/// Whether a `|` after this token opens a capture: `if (x) |v|`,
/// `else |err|`, `catch |err|`, `=> |v|`, `errdefer |err|`.
fn capturesAfter(previous: Token.Tag) bool {
    return switch (previous) {
        .r_paren, .keyword_else, .keyword_catch, .equal_angle_bracket_right, .keyword_errdefer => true,
        else => false,
    };
}

/// Whether a token after a `}` starts a statement or a declaration, so
/// that what the brace closed is done with: a name, a literal, or a
/// keyword that is not one an expression goes on with (`} else`,
/// `} catch`). After any other token, an operator or a `.`, what was open
/// still is: to end the run at `struct {}!struct {}!...` would let it
/// nest unseen.
fn startsAnew(tag: Token.Tag) bool {
    return switch (tag) {
        .keyword_else, .keyword_catch, .keyword_orelse, .keyword_and, .keyword_or => false,
        .identifier, .builtin, .string_literal, .char_literal, .number_literal => true,
        .multiline_string_literal_line, .doc_comment, .container_doc_comment => true,
        else => if (tag.lexeme()) |text| Token.getKeyword(text) != null else false,
    };
}

/// A file made of `parts`: what comes first, `count` copies of the
/// second, the third, `count` copies of the fourth, and the last.
fn repeated(gpa: std.mem.Allocator, parts: [5][]const u8, count: usize) ![:0]u8 {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll(parts[0]);
    for (0..count) |_| try text.writer.writeAll(parts[1]);
    try text.writer.writeAll(parts[2]);
    for (0..count) |_| try text.writer.writeAll(parts[3]);
    try text.writer.writeAll(parts[4]);
    return gpa.dupeSentinel(u8, text.written(), 0);
}

/// The file of `parts` nested as deep as `bound` lets it, less a little.
fn deepest(comptime bound: u32, gpa: std.mem.Allocator, parts: [5][]const u8) ![:0]u8 {
    const probe = try repeated(gpa, parts, bound);
    defer gpa.free(probe);
    const crossed = past(bound, probe) orelse return error.TestUnexpectedResult;
    const text = try repeated(gpa, parts, (crossed - parts[0].len) / parts[1].len -| 4);
    errdefer gpa.free(text);
    try std.testing.expectEqual(null, past(bound, text));
    return text;
}

const in_fn = "fn f(x: anytype) !void {\n    ";

/// Ways to nest. Each of them, deep enough, ends zigvet 0.68.0 in a
/// segmentation fault: in the parser, or in a rule's walk of the tree.
const nests = [_][5][]const u8{
    // Brackets.
    .{ "fn f(out: []u32) void {\n", "for (out) |*o| {\n", "o.* = 0;\n", "}\n", "}\n" },
    .{ "fn f(x: u32) u32 {\n    return ", "(", "x", ")", ";\n}\n" },
    .{ "const T = ", "struct { a: ", "u8", " }", ";\n" },
    .{ "const t = ", ".{", "1", "}", ";\n" },
    .{ "const t = ", ".{ .a = ", "1", " }", ";\n" },
    .{ in_fn ++ "_ = ", "f(", "x", ")", ";\n}\n" },
    .{ in_fn ++ "g(", "g(1, ", "2", ")", ");\n}\n" },
    .{ in_fn ++ "_ = ", "x[", "0", "]", ";\n}\n" },
    .{ "const T = ", "fn (", "u8", ") void", ";\n" },
    .{ in_fn, "{", "", "}", "\n}\n" },
    .{ in_fn, "a: {", "", "}", "\n}\n" },
    .{ in_fn ++ "return ", "switch (x) { else => ", "1", " }", ";\n}\n" },
    .{ in_fn, "switch (x) { else => ", "g()", ", }", "\n}\n" },
    .{ "fn f() void {\n", "const S = struct { fn f() void {\n", "", "}};\n", "}\n" },
    .{ "test {\n", "_ = struct { test {\n", "", "}};\n", "}\n" },
    .{ in_fn ++ "_ = ", "if (x) (", "1", ") else 2", ";\n}\n" },
    .{ in_fn ++ "_ = ", "x orelse (", "x", ")", ";\n}\n" },
    .{ in_fn ++ "_ = ", "x catch {", "", "}", ";\n}\n" },
    .{ in_fn ++ "_ = ", "if (x) blk: { break :blk ", "1", "; } else 2", ";\n}\n" },
    // No bracket left open.
    .{ "fn f(x: i32) i32 {\n    return ", "-", "x", "", ";\n}\n" },
    .{ in_fn ++ "_ = ", "!", "x", "", ";\n}\n" },
    .{ in_fn ++ "_ = ", "& ", "x", "", ";\n}\n" },
    .{ in_fn ++ "_ = ", "try ", "x", "", ";\n}\n" },
    .{ in_fn ++ "_ = ", "comptime ", "x", "", ";\n}\n" },
    .{ in_fn ++ "_ = ", "nosuspend ", "x", "", ";\n}\n" },
    .{ in_fn, "return ", "x", "", ";\n}\n" },
    .{ in_fn, "defer ", "x()", "", ";\n}\n" },
    .{ in_fn, "errdefer ", "x()", "", ";\n}\n" },
    .{ in_fn ++ "a: { ", "break :a ", "x; }", "", "\n}\n" },
    .{ "fn f(x: u32) u32 {\n    return x", " + x", "", "", ";\n}\n" },
    .{ "fn f(x: anytype) u32 {\n    return x", ".a", "", "", ";\n}\n" },
    .{ "fn f(x: anytype) u32 {\n    return x", ".*", "", "", ";\n}\n" },
    .{ "fn f(x: anytype) u32 {\n    return x", ".?", "", "", ";\n}\n" },
    .{ "fn f(x: anytype) u32 {\n    return x", "()", "", "", ";\n}\n" },
    .{ "fn f(x: ?u32) u32 {\n    return x", " orelse x", "", "", " orelse 0;\n}\n" },
    .{ in_fn ++ "_ = x", " catch x", "", "", ";\n}\n" },
    .{ in_fn ++ "_ = x", " catch |e| x", "", "", ";\n}\n" },
    .{ "fn f(x: u32) u32 {\n    if (x == 0) return 0", " else if (x == 1) return 1", "", "", " else return 2;\n}\n" },
    .{ "fn f(x: u32) u32 {\n    if (x == 0) { return 0; }", " else if (x == 1) { return 1; }", "", "", " else { return 2; }\n}\n" },
    .{ in_fn ++ "return if (x) 1", " else if (x) 2", "", "", " else 0;\n}\n" },
    .{ in_fn ++ "_ = ", "if (x) 1 else ", "2", "", ";\n}\n" },
    .{ in_fn, "if (x) ", "g()", "", ";\n}\n" },
    .{ in_fn, "if (x) |v| ", "g()", "", ";\n}\n" },
    .{ in_fn, "while (x) ", "g()", "", ";\n}\n" },
    .{ in_fn, "while (x) : (x += 1) ", "g()", "", ";\n}\n" },
    .{ in_fn, "for (x) |v| ", "g()", "", ";\n}\n" },
    .{ in_fn, "inline for (x) |v| ", "g()", "", ";\n}\n" },
    .{ "const T = ", "*", "u8", "", ";\n" },
    .{ "const T = ", "*const ", "u8", "", ";\n" },
    .{ "const T = ", "?", "u8", "", ";\n" },
    .{ "const T = ", "[]", "u8", "", ";\n" },
    .{ "const T = ", "[1]", "u8", "", ";\n" },
    .{ "const T = ", "E!", "u8", "", ";\n" },
    // Each of these got past a count that was less careful. A comma
    // between two captures ends nothing, by value or by pointer.
    .{ in_fn, "for (x, x) |a, b| ", "g()", "", ";\n}\n" },
    .{ in_fn, "for (x, x) |*a, *b| ", "g()", "", ";\n}\n" },
    // A closer of the wrong kind closes nothing: the parser gives the
    // statement up and goes on inside the braces it has open.
    .{ "fn f() void {\n", "{{{{ ]]]] ;\n", "", "", "}\n" },
    // After a `}`, an operator goes on with what was open.
    .{ "const T = ", "struct {}!", "u8", "", ";\n" },
    // A `|` after a `)` that is no capture hides nothing after it.
    .{ "const t = (a) | ", "*", "u8", "", ";\n" },
};

test "too deep: nested past the limit, by brackets or with none" {
    const gpa = std.testing.allocator;
    for (nests) |parts| {
        const text = try repeated(gpa, parts, limit);
        defer gpa.free(text);
        try std.testing.expect(tooDeep(text) != null);
        // And a fortieth as deep, which is deeper than anyone writes.
        const shallow = try repeated(gpa, parts, limit / 40);
        defer gpa.free(shallow);
        try std.testing.expectEqual(null, tooDeep(shallow));
    }
}

test "too deep at half of where a Debug build's stack runs out" {
    const gpa = std.testing.allocator;
    // How deep each could go before zigvet 0.68.0, built in Debug mode,
    // overflowed an 8 MB stack (macOS arm64), halved. What the limit and
    // a bracket's weight are for is that every one of these is refused.
    const measured = [_]struct { parts: [5][]const u8, half: usize }{
        .{ .parts = .{ "const T = ", "E!", "u8", "", ";\n" }, .half = 6_025 / 2 },
        .{ .parts = .{ in_fn ++ "_ = ", "comptime ", "x", "", ";\n}\n" }, .half = 6_398 / 2 },
        .{ .parts = .{ in_fn, "while (x) ", "g()", "", ";\n}\n" }, .half = 5_278 / 2 },
        .{ .parts = .{ in_fn ++ "return if (x) 1", " else if (x) 2", "", "", " else 0;\n}\n" }, .half = 5_464 / 2 },
        .{ .parts = .{ in_fn, "for (x) |v| ", "g()", "", ";\n}\n" }, .half = 5_091 / 2 },
        .{ .parts = .{ "fn f(out: []u32) void {\n", "for (out) |*o| {\n", "o.* = 0;\n", "}\n", "}\n" }, .half = 3_478 / 2 },
        .{ .parts = .{ in_fn ++ "_ = ", "x catch {", "", "}", ";\n}\n" }, .half = 3_037 / 2 },
        .{ .parts = .{ "const T = ", "fn (", "u8", ") void", ";\n" }, .half = 2_103 / 2 },
        .{ .parts = .{ in_fn ++ "_ = ", "f(", "x", ")", ";\n}\n" }, .half = 2_009 / 2 },
        .{ .parts = .{ in_fn ++ "_ = ", "x[", "0", "]", ";\n}\n" }, .half = 2_009 / 2 },
        .{ .parts = .{ "const t = ", ".{ .a = ", "1", " }", ";\n" }, .half = 1_636 / 2 },
        .{ .parts = .{ "fn f(x: u32) u32 {\n    return ", "(", "x", ")", ";\n}\n" }, .half = 1_607 / 2 },
        .{ .parts = .{ "const T = ", "struct { a: ", "u8", " }", ";\n" }, .half = 1_607 / 2 },
        .{ .parts = .{ "const t = ", ".{", "1", "}", ";\n" }, .half = 1_607 / 2 },
        .{ .parts = .{ in_fn ++ "_ = ", "x orelse (", "x", ")", ";\n}\n" }, .half = 1_543 / 2 },
        .{ .parts = .{ in_fn ++ "return ", "switch (x) { else => ", "1", " }", ";\n}\n" }, .half = 1_373 / 2 },
        .{ .parts = .{ in_fn ++ "_ = ", "if (x) (", "1", ") else 2", ";\n}\n" }, .half = 1_262 / 2 },
        .{ .parts = .{ "test {\n", "_ = struct { test {\n", "", "}};\n", "}\n" }, .half = 1_028 / 2 },
        .{ .parts = .{ "fn f() void {\n", "const S = struct { fn f() void {\n", "", "}};\n", "}\n" }, .half = 982 / 2 },
        .{ .parts = .{ in_fn ++ "_ = ", "if (x) blk: { break :blk ", "1", "; } else 2", ";\n}\n" }, .half = 935 / 2 },
    };
    for (measured) |shape| {
        const text = try repeated(gpa, shape.parts, shape.half);
        defer gpa.free(text);
        try std.testing.expect(tooDeep(text) != null);
    }
}

test "not too deep: what is long and not nested" {
    const gpa = std.testing.allocator;
    // Thousands of each, one after another: nothing is open across them.
    const long = [_][5][]const u8{
        .{ "", "fn f() void {}\n", "", "", "" },
        .{ "", "test \"t\" {\n    if (true) {} else {}\n    while (false) {}\n}\n", "", "", "" },
        .{ "fn f(x: u32) void {\n", "    if (x > 1) { g(x); }\n    for (0..x) |i| { g(i); }\n    switch (x) { else => {} }\n", "", "", "}\n" },
        .{ "fn f(a: []u8, b: []u8) void {\n", "    for (a, b) |x, *y| g(x, y);\n    a: { break :a; }\n", "", "", "}\n" },
        .{ "fn f(x: U) void {\n    switch (x) {\n", "        .a => |v, i| g(v, i),\n", "", "", "        else => {},\n    }\n}\n" },
        .{ "const t = [_]u32{", " 1 + 2 * 3,", "", "", " 0 };\n" },
        // A `|` after a `)` is taken for a capture until a token says not.
        .{ "const t = [_]u32{ (a) | b,", " c, .d, -1, e | f,", "", "", " 0 };\n" },
        .{ "const T = struct {\n", "    a: u32 = 0,\n    pub fn m(t: T) u32 { return t.a; }\n", "", "", "};\n" },
        .{ "const t = .{\n", "    .{ .a = 1, .b = .{ 2, 3 } },\n", "", "", "};\n" },
        .{ "fn f(x: u32) u32 {\n    return switch (x) {\n", "        1 => blk: { break :blk 2; },\n", "", "", "        else => 0,\n    };\n}\n" },
        .{ "const s =\n", "    \\\\a line of a string, and another\n", "", "", ";\n" },
        .{ "", "/// A comment for the documentation.\n", "", "", "const x = 1;\n" },
        .{ "fn f() void {\n", "    g(1, 2) catch {};\n    _ = h() orelse 0;\n", "", "", "}\n" },
    };
    for (long) |parts| {
        const text = try repeated(gpa, parts, 3 * limit);
        defer gpa.free(text);
        try std.testing.expectEqual(null, tooDeep(text));
    }
    // Brackets that close what was never opened do not count against it.
    try std.testing.expectEqual(null, tooDeep("}}}} )))) ]]]] fn f() void {}"));
}

/// What `source` has open where it ends.
fn openAt(source: [:0]const u8) u32 {
    var measure: Measure(limit) = .{};
    var tokenizer: std.zig.Tokenizer = .init(source);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return measure.open + measure.run;
        _ = measure.take(token.tag);
    }
}

test "what counts: a bracket open for four, an operator or keyword for one, a name for nothing" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(2, openAt("const x ="));
    try expectEqual(5, openAt("const x = - - -"));
    try expectEqual(2 + bracket, openAt("const x = ("));
    // Closed, a bracket is one level over what it follows.
    try expectEqual(3, openAt("const x = (a + b)"));
    try expectEqual(5, openAt("const x = a.b.c(d, e)"));
    try expectEqual(0, openAt("const x = a.b.c(d, e);"));
    // A comma ends what its neighbour had open, at its own level only.
    try expectEqual(bracket, openAt("f(a - b, c,"));
    try expectEqual(bracket + 1, openAt("f(a - b, c *"));
    // Not one between two captures, where the loop is still open.
    try expectEqual(5, openAt("for (a, b) |x, y| for"));
    try expectEqual(7, openAt("for (a, b) |*x, *y| for"));
    try expectEqual(bracket + 1, openAt("f(a | b, c |"));
    try expectEqual(2, openAt("(a) | b, c, d"));
    try expectEqual(0, openAt("(a) | b, c, .d,"));
    try expectEqual(3 + bracket + 2, openAt("x = switch (y) { .a => |v, i| g(v, i), .b =>"));
    // Braces closed are over nothing, and what follows them says whether
    // the statement goes on.
    try expectEqual(5 + bracket, openAt("if (a) { b(); } else if (c) {"));
    try expectEqual(0, openAt("if (a) { b(); } c"));
    try expectEqual(1, openAt("if (a) { b(); } while"));
    try expectEqual(4, openAt("const T = struct {}!"));
    // A closer closes its own kind.
    try expectEqual(4 * bracket, openAt("{{{{ ]]]] ))))"));
    try expectEqual(2 * bracket, openAt("{{{{ ]] }}"));
    try expectEqual(0, openAt("}}}} )))) ]]]]"));

    // Where a file goes past the limit: `const` and `=`, then the
    // operators, and the first one too many.
    const gpa = std.testing.allocator;
    const signs = try repeated(gpa, .{ "const x = ", "-", "1;\n", "", "" }, 2 * limit);
    defer gpa.free(signs);
    try expectEqual("const x = ".len + limit - 2, tooDeep(signs).?);
}

test "half as much again as the limit goes through the parser and every rule" {
    const vet = @import("vet.zig");
    const report = @import("report.zig");
    const gpa = std.testing.allocator;
    // The limit is for the stack, which a Debug build such as this one
    // fills soonest. Past the limit by half and still standing, here and
    // on each system the tests run on, is the room it leaves.
    for (nests) |parts| {
        const text = try deepest(limit + limit / 2, gpa, parts);
        defer gpa.free(text);
        try std.testing.expect(tooDeep(text) != null);
        var written: std.Io.Writer.Allocating = .init(gpa);
        defer written.deinit();
        var out: report.Out = .init(gpa, &written.writer, .text);
        defer out.deinit();
        _ = try vet.vetSource(gpa, "deep.zig", text, .{}, &out);
    }
}

test "a file too deep is named and not checked, and the run goes on to the rest" {
    const test_options = @import("test_options");
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn g() u8 {\n    return 1;\n}\n" });
    const over = try repeated(gpa, nests[1], limit);
    defer gpa.free(over);
    try tmp.dir.writeFile(io, .{ .sub_path = "deep.zig", .data = over });
    // Each shape as deep as is still read: the whole run stands it, what
    // is gathered from every file before the rules as well.
    for (nests, 0..) |parts, i| {
        const text = try deepest(limit, gpa, parts);
        defer gpa.free(text);
        try tmp.dir.writeFile(io, .{ .sub_path = try arena.print("edge{d}.zig", .{i}), .data = text });
    }
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.zigvet_exe, gpa);
    defer gpa.free(exe);

    const result = try std.process.run(gpa, io, .{ .argv = &.{ exe, "--summary", "." }, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    const said = try arena.print("zigvet: deep.zig:2:{d}: nested too deep here to check, past {d} (an open bracket counts for {d}, an operator or a keyword for 1): not checked\n", .{ "    return ".len + (limit - 7) / bracket + 1, limit, bracket });
    try std.testing.expect(std.mem.find(u8, result.stderr, said) != null);
    const checked = try arena.print("zigvet: checked {d} files, ", .{nests.len + 1});
    try std.testing.expect(std.mem.find(u8, result.stderr, checked) != null);
}
