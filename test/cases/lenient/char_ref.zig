// An XML character reference read with `parseInt`, which takes `&#+65;`,
// `&#0_65;` and `&#x4_1;` as `A`, and `&#-0;` as a NUL (#333). XML 1.0 has
// CharRef ::= '&#' [0-9]+ ';' | '&#x' [0-9a-fA-F]+ ';', and a parser that
// refuses the others, as XML has it, reads the document otherwise.
const std = @import("std");

/// The issue's own: the text between `&` and `;`.
pub fn charRef(name: []const u8) ?u8 {
    if (name.len < 2 or name[0] != '#') return null;
    return if (name[1] == 'x')
        std.fmt.parseInt(u8, name[2..], 16) catch null
    else
        std.fmt.parseInt(u8, name[1..], 10) catch null;
}

/// Through a local, and `X` as well as `x`.
pub fn entity(name: []const u8) ?u21 {
    if (name.len < 2 or name[0] != '#') return null;
    const hex = name[1] == 'x' or name[1] == 'X';
    return (if (hex) std.fmt.parseInt(u21, name[2..], 16) else std.fmt.parseInt(u21, name[1..], 10)) catch null;
}

// Not reported.

/// The end found by a scan of the digits, so they are checked there.
fn referenceEnd(text: []const u8, amp: usize) ?usize {
    var at = amp + 2;
    const hex = at < text.len and text[at] == 'x';
    if (hex) at += 1;
    const digits = at;
    while (at < text.len and (if (hex) std.ascii.isHex(text[at]) else std.ascii.isDigit(text[at]))) at += 1;
    if (at == digits or at >= text.len or text[at] != ';') return null;
    return at;
}

pub fn scanned(text: []const u8, amp: usize) ?u21 {
    if (amp + 1 >= text.len or text[amp + 1] != '#') return null;
    const end = referenceEnd(text, amp) orelse return null;
    const reference = text[amp + 1 .. end];
    if (reference[0] == '#') {
        return (if (reference[1] == 'x')
            std.fmt.parseInt(u21, reference[2..], 16)
        else
            std.fmt.parseInt(u21, reference[1..], 10)) catch null;
    }
    return null;
}

/// Each digit checked first.
pub fn checked(name: []const u8) ?u21 {
    if (name.len < 3 or name[0] != '#' or name[1] != 'x') return null;
    for (name[2..]) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(u21, name[2..], 16) catch null;
}

/// An id after a '#', with no `x` form beside it.
pub fn issueNumber(s: []const u8, w: usize, end: usize) ?u64 {
    if (s[w] == '#') return std.fmt.parseInt(u64, s[w + 1 .. end], 10) catch null;
    return null;
}

comptime {
    _ = &charRef;
    _ = &entity;
    _ = &scanned;
    _ = &checked;
    _ = &issueNumber;
}

// error
//
// :11:9: error: `std.fmt.parseInt` reads `name[2..]`, a character reference, and takes `+41`, `4_1` and `-0` as well as hex digits, where it is hex digits alone (XML 1.0): `&#x+41;` reads as `A` and `&#x-0;` as a NUL, where a parser that refuses them, as XML has it, reads the document otherwise
// :13:9: error: `std.fmt.parseInt` reads `name[1..]`, a character reference, and takes `+65`, `0_65` and `-0` as well as digits, where it is digits alone (XML 1.0): `&#+65;` reads as `A` and `&#-0;` as a NUL, where a parser that refuses them, as XML has it, reads the document otherwise
// :20:22: error: `std.fmt.parseInt` reads `name[2..]`, a character reference, and takes `+41`, `4_1` and `-0` as well as hex digits, where it is hex digits alone (XML 1.0): `&#x+41;` reads as `A` and `&#x-0;` as a NUL, where a parser that refuses them, as XML has it, reads the document otherwise
// :20:64: error: `std.fmt.parseInt` reads `name[1..]`, a character reference, and takes `+65`, `0_65` and `-0` as well as digits, where it is digits alone (XML 1.0): `&#+65;` reads as `A` and `&#-0;` as a NUL, where a parser that refuses them, as XML has it, reads the document otherwise
