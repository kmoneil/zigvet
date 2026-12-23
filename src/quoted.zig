//! The text of a report on one line, whatever code it quotes (#507). A
//! rule quotes an expression as the file has it, line breaks and all, and
//! what reads reports by line (an editor's problem matcher, `grep`, a
//! script) would get the first piece of one and lose the rest:
//!
//!     return @min(
//!         small, // the caller's
//!         200,
//!     ) * 4;
//!
//! is quoted as `@min(small, 200) * 4`. A line break and the indentation
//! after it become a space, or nothing just inside `(` and `[`; the comma
//! that ends the last line goes, and so does a comment, which would take
//! the rest of the line with it. A string of `\\` lines, which cannot be
//! written on one, becomes `...`. What is then still long is cut in its
//! middle. Code written on one line is quoted as it is, however long.

const std = @import("std");

/// The longest that code written over several lines is quoted whole, in
/// bytes: ninety-nine in a hundred quotes of code on one line are shorter.
const longest = 100;

const cut_mark = " ... ";

/// `text`, a message or a hint, on one line. Done in place, since it never
/// grows: what is given back is the start of `text`.
pub fn oneLine(text: []u8) []u8 {
    if (std.mem.findScalar(u8, text, '\n') == null) return text;
    var l: Line = .{ .text = text };
    while (l.from < text.len) switch (text[l.from]) {
        '`' => l.quote(),
        '\n' => l.join(0),
        else => l.keep(1),
    };
    return text[0..l.len];
}

/// A text being put on one line, over itself.
const Line = struct {
    text: []u8,
    /// How much of `text` is the line so far.
    len: usize = 0,
    /// Where the rest of the text is still to be read, never before `len`.
    from: usize = 0,

    /// Reads a quote, from its backtick to the one that ends it.
    fn quote(l: *Line) void {
        l.keep(1);
        const start = l.len;
        var broken = false;
        while (l.from < l.text.len) switch (l.text[l.from]) {
            '`' => break,
            '"', '\'' => l.keep(literal(l.text[l.from..])),
            '/' => if (l.comment()) |end| {
                l.from = end;
            } else l.keep(1),
            '\\' => if (l.startsWith("\\\\")) l.lines() else l.keep(1),
            '\n' => {
                broken = true;
                l.join(start);
            },
            else => l.keep(1),
        };
        if (broken) l.cut(start);
        // The backtick that ends it, unless the text ended first.
        if (l.from < l.text.len) l.keep(1);
    }

    /// Moves the next `n` bytes to the line.
    fn keep(l: *Line, n: usize) void {
        @memmove(l.text[l.len..][0..n], l.text[l.from..][0..n]);
        l.len += n;
        l.from += n;
    }

    /// Reads a line break and the blanks around it, in a quote that starts
    /// at `start` of the line, and writes the space it becomes, if any.
    fn join(l: *Line, start: usize) void {
        l.from = std.mem.findNonePos(u8, l.text, l.from, " \t\r\n") orelse l.text.len;
        while (l.len > start and std.mem.findScalar(u8, " \t\r", l.text[l.len - 1]) != null) l.len -= 1;
        if (l.from == l.text.len) return;
        const next = l.text[l.from];
        if (l.len > start and l.text[l.len - 1] == ',' and std.mem.findScalar(u8, ")]}", next) != null) l.len -= 1;
        if (l.len == start) return;
        const before = l.text[l.len - 1];
        if (before == '(' or before == '[' or std.mem.findScalar(u8, ")],;`", next) != null) return;
        l.text[l.len] = ' ';
        l.len += 1;
    }

    /// Where the comment that starts here ends, if one does: at the line
    /// break after it.
    fn comment(l: *const Line) ?usize {
        if (!l.startsWith("//")) return null;
        return std.mem.findScalarPos(u8, l.text, l.from, '\n');
    }

    /// Reads a string written in `\\` lines, all of them, as `...`. One of
    /// a single empty line, the only one there is no room for, is `""`.
    fn lines(l: *Line) void {
        const start = l.from;
        var next = start;
        while (std.mem.startsWith(u8, l.text[next..], "\\\\")) {
            l.from = std.mem.findScalarPos(u8, l.text, next, '\n') orelse l.text.len;
            next = std.mem.findNonePos(u8, l.text, l.from, " \t\r\n") orelse l.text.len;
        }
        const as: []const u8 = if (l.from - start < 3) "\"\"" else "...";
        @memcpy(l.text[l.len..][0..as.len], as);
        l.len += as.len;
    }

    /// Cuts the quote from `start` to the end of the line in its middle, at
    /// spaces if there are any near, when it is longer than is quoted whole.
    fn cut(l: *Line, start: usize) void {
        const code = l.text[start..l.len];
        if (code.len <= longest) return;
        const half = (longest - cut_mark.len) / 2;
        const quarter = half / 2;
        var head = quarter + (std.mem.findScalarLast(u8, code[quarter..half], ' ') orelse half - quarter);
        while (head > 0 and isContinuation(code[head])) head -= 1;
        const last = code.len - half;
        var tail = if (std.mem.findScalar(u8, code[last..][0..quarter], ' ')) |at| last + at + 1 else last;
        while (tail < code.len and isContinuation(code[tail])) tail += 1;
        const rest = code[tail..];
        @memcpy(code[head..][0..cut_mark.len], cut_mark);
        @memmove(code[head + cut_mark.len ..][0..rest.len], rest);
        l.len = start + head + cut_mark.len + rest.len;
    }

    fn startsWith(l: *const Line, what: []const u8) bool {
        return std.mem.startsWith(u8, l.text[l.from..], what);
    }
};

/// How long the string or character that `text` starts with is, with its
/// quotes, or 1 where the quote mark has no other on its line: then it is
/// not one, as in "the file's".
fn literal(text: []const u8) usize {
    const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    var i: usize = 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == line[0]) return i + 1;
        if (line[i] == '\\') i += 1;
    }
    return 1;
}

/// Whether `byte` is inside a character of UTF-8, not at its start.
fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn expectOneLine(expected: []const u8, text: []const u8) !void {
    const copy = try std.testing.allocator.dupe(u8, text);
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings(expected, oneLine(copy));
}

test "code over several lines is quoted on one, as a formatter would have it" {
    try expectOneLine("`@min(small, 200) * 4` is computed in u8, and `@min(small, 200)` can return 200",
        \\`@min(
        \\        small,
        \\        200,
        \\    ) * 4` is computed in u8, and `@min(
        \\        small,
        \\        200,
        \\    )` can return 200
    );
    try expectOneLine("`f(.{ .a = 1, .b = x[i] })`",
        \\`f(.{
        \\    .a = 1,
        \\    .b = x[
        \\        i
        \\    ],
        \\})`
    );
    try expectOneLine("`if (a) b else c`", "`if (a)\r\n    b\r\n\r\nelse \t\r\n    c`");
    try expectOneLine("`f()`", "`f(\n)`");
    try expectOneLine("`x`", "`\n    x\n`");
}

test "a comment goes, and a string of lines is `...`" {
    try expectOneLine("`f(a, b)`",
        \\`f(
        \\    a, // the `first`
        \\    // and
        \\    b, // the last
        \\)`
    );
    try expectOneLine("`w.print(..., .{x})`",
        \\`w.print(
        \\    \\{d} "
        \\    \\`
        \\, .{x})`
    );
    try expectOneLine("`f(\"\", \"\" ++ x)`",
        \\`f(
        \\    \\
        \\, 
        \\    \\
        \\    ++ x)`
    );
}

test "what is in a string or a character is left as it is" {
    try expectOneLine("`f(\"a \\\" // `b` (\", '`', '\"', '\\'')`",
        \\`f(
        \\    "a \" // `b` (",
        \\    '`',
        \\    '"',
        \\    '\'',
        \\)`
    );
}

test "text around the quotes, and quotes of what is no code" {
    try expectOneLine("the file's `a b`, a proxy's `'`, `\"` or `+5` and `f(x)`", "the file's `a\n b`, a proxy's `'`, `\"` or `+5` and `f(\n x)`");
    try expectOneLine("`a b` at `http://c`", "`a\n b` at `http://c`");
    try expectOneLine("two words", "two\n  words");
    try expectOneLine("`never ended", "`never\n  ended");
    try expectOneLine("`http://a`", "`http://a`");
}

test "long code is cut in its middle, and only if it was over several lines" {
    const argument = "a_name_of_twenty_two, ";
    const three = argument ++ argument ++ argument;
    const args = three ++ argument ++ argument ++ "a_name_of_twenty_two";
    try expectOneLine("`f(a_name_of_twenty_two, a_name_of_twenty_two, ... a_name_of_twenty_two, a_name_of_twenty_two)` or `x`", "`f(\n" ++ args ++ "\n)` or `x`");
    try expectOneLine("`f(" ++ args ++ ")` `a b`", "`f(" ++ args ++ ")` `a\n b`");
    // As long as is quoted whole, then a byte longer with no space near
    // its middle, then with characters of two bytes there.
    const x: [longest]u8 = @splat('x');
    try expectOneLine("`y " ++ x[2..] ++ "`", "`y\n" ++ x[2..] ++ "`");
    try expectOneLine("`y " ++ x[0..45] ++ " ... " ++ x[0..47] ++ "`", "`y\n" ++ x[1..] ++ "`");
    const e = "ééééééééééé";
    try expectOneLine("`y " ++ e ++ e ++ " ... " ++ e ++ e ++ "é`", "`y\n" ++ e ++ e ++ e ++ e ++ e ++ e ++ "`");
}

test "any bytes: one line, no longer than they were" {
    var random: std.Random.DefaultPrng = .init(507);
    const bytes = "`\n\n,()[]{}\"'\\\\/ /a.\xc3\xa9";
    var buffer: [400]u8 = undefined;
    for (0..20_000) |_| {
        const text = buffer[0..random.random().uintLessThan(u16, buffer.len)];
        for (text) |*byte| byte.* = bytes[random.random().uintLessThan(u8, bytes.len)];
        const line = oneLine(text);
        try std.testing.expect(line.len <= text.len);
        // Only a text that has none is given back with a line break.
        try std.testing.expectEqual(null, std.mem.findScalar(u8, line, '\n'));
    }
}
