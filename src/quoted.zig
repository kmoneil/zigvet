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
//! middle. Code written on one line is quoted as it is, but for what is
//! longer than anyone writes: a finding for each of 4,000 targets that
//! quotes them all printed 140 MB for a file of 70 KB (#578).

const std = @import("std");

/// The longest that code written over several lines is quoted whole, in
/// bytes: ninety-nine in a hundred quotes of code on one line are shorter.
const longest = 100;

/// The same for code written on one line: of 10,466 quotes in reports on
/// public code, the longest is 394.
const longest_line = 400;

const cut_mark = " ... ";

/// `text`, a message or a hint, on one line. Done in place, since it never
/// grows: what is given back is the start of `text`.
pub fn oneLine(text: []u8) []u8 {
    const several = std.mem.findScalar(u8, text, '\n') != null;
    if (!several and text.len <= longest_line) return text;
    var l: Line = .{ .text = text, .several = several };
    while (l.from < text.len) switch (text[l.from]) {
        '`' => l.quote(),
        '\n' => l.join(0),
        else => l.keep(1),
    };
    return text[0..l.len];
}

/// `code` no longer than is quoted of one line, for a rule that names it in
/// more findings than it is written in, and with no quote around it. Done
/// in place, as `oneLine` is.
pub fn short(code: []u8) []u8 {
    var l: Line = .{ .text = code, .several = false, .len = code.len, .from = code.len };
    l.cut(0, longest_line);
    return code[0..l.len];
}

/// The longest operand quoted whole, in bytes.
const longest_operand = 60;

/// `code`, an operand, for a message that writes its operator again with
/// other parentheses, or `...` for one too long to read there, or on more
/// than one line. That also keeps what is written of an expression in an
/// operand of another, and so on down, from growing with the depth.
pub fn operand(code: []const u8) []const u8 {
    const whole = code.len <= longest_operand and std.mem.findScalar(u8, code, '\n') == null;
    return if (whole) code else "...";
}

/// A text being put on one line, over itself.
const Line = struct {
    text: []u8,
    /// Whether it is over several lines as it is given.
    several: bool,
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
            '\\' => if (l.several and l.startsWith("\\\\")) l.lines() else l.keep(1),
            '\n' => {
                broken = true;
                l.join(start);
            },
            else => l.keep(1),
        };
        l.cut(start, if (broken) longest else longest_line);
        // The backtick that ends it, unless the text ended first.
        if (l.from < l.text.len) l.keep(1);
    }

    /// Moves the next `n` bytes to the line.
    fn keep(l: *Line, n: usize) void {
        if (l.len != l.from) @memmove(l.text[l.len..][0..n], l.text[l.from..][0..n]);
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
    /// spaces if there are any near, when it is longer than `most`.
    fn cut(l: *Line, start: usize, most: usize) void {
        const code = l.text[start..l.len];
        if (code.len <= most) return;
        const half = (most - cut_mark.len) / 2;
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

test "long code is cut in its middle, sooner if it was over several lines" {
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

test "code on one line is cut when it is longer than anyone writes (#578)" {
    const x: [longest_line + 1]u8 = @splat('x');
    // As long as is quoted whole, in a text that is longer, and a byte more.
    try expectOneLine("is `" ++ x[1..] ++ "` read", "is `" ++ x[1..] ++ "` read");
    try expectOneLine("is `" ++ x[0..197] ++ " ... " ++ x[0..197] ++ "` read", "is `" ++ x ++ "` read");
    var code = x;
    try std.testing.expectEqualStrings(x[0..197] ++ " ... " ++ x[0..197], short(&code));
    try std.testing.expectEqualStrings(x[0..12], short(code[0..12]));
    // Each quote by itself, and what is around them not at all.
    try expectOneLine(&x ++ " `" ++ x[0..300] ++ "` `" ++ x[0..300] ++ "`", &x ++ " `" ++ x[0..300] ++ "` `" ++ x[0..300] ++ "`");
    // A line of a string that is not over several is no more than it says.
    try expectOneLine("`f(\\\\a)` " ++ x, "`f(\\\\a)` " ++ x);
}

test "any bytes: one line, no longer than they were" {
    var random: std.Random.DefaultPrng = .init(507);
    const bytes = "`\n\n,()[]{}\"'\\\\/ /a.\xc3\xa9";
    var buffer: [1000]u8 = undefined;
    var before: [buffer.len]u8 = undefined;
    for (0..20_000) |_| {
        const text = buffer[0..random.random().uintLessThan(u16, buffer.len)];
        // Half of them have no line break to begin with.
        const some = bytes[if (random.random().boolean()) 3 else 0..];
        for (text) |*byte| byte.* = some[random.random().uintLessThan(u8, @intCast(some.len))];
        @memcpy(before[0..text.len], text);
        const several = std.mem.findScalar(u8, text, '\n') != null;
        const line = oneLine(text);
        if (!several and text.len <= longest_line) try std.testing.expectEqualStrings(before[0..text.len], line);
        try std.testing.expect(line.len <= text.len);
        // Only a text that has none is given back with a line break.
        try std.testing.expectEqual(null, std.mem.findScalar(u8, line, '\n'));
    }
}
