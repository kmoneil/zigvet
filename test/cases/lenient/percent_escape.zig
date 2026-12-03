// A percent-escape read with `parseInt`, which takes `%+5` as byte 5 and
// `%-0` as a NUL (#333). RFC 3986 has an escape as "%" HEXDIG HEXDIG, and
// a URL reader beside it that refuses them reads the name, password or
// path otherwise.
const std = @import("std");

/// The issue's own: a URL part with its escapes decoded.
pub fn percentDecode(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '%') {
            try out.append(gpa, s[i]);
            continue;
        }
        if (i + 3 > s.len) return error.InvalidUrl;
        try out.append(gpa, try std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16));
        i += 2;
    }
    return out.toOwnedSlice(gpa);
}

/// std.Uri's shape: the '%' found by a search, the two bytes after it.
pub fn formatRaw(text: []const u8, w: *std.Io.Writer) !void {
    var start: usize = 0;
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, text, index, '%')) |percent| {
        index = percent + 1;
        if (text.len - index < 2) continue;
        const c = std.fmt.parseInt(u8, text[index..][0..2], 16) catch continue;
        try w.print("{s}{c}", .{ text[start..percent], c });
        start = percent + 3;
        index = percent + 3;
    }
    try w.writeAll(text[start..]);
}

/// Read backwards, the escape's three bytes taken whole.
pub fn lastEscape(input: []const u8) ?u8 {
    if (input.len < 3) return null;
    const maybe = input[input.len - 3 ..][0..3];
    if (maybe[0] == '%') return std.fmt.parseInt(u8, maybe[1..], 16) catch null;
    return null;
}

// Not reported.

/// Each digit decoded alone.
pub fn strict(s: []const u8, i: usize) ?u8 {
    if (i + 3 > s.len or s[i] != '%') return null;
    const hi = std.fmt.charToDigit(s[i + 1], 16) catch return null;
    const lo = std.fmt.charToDigit(s[i + 2], 16) catch return null;
    return (hi << 4) | lo;
}

/// Both bytes checked first.
pub fn checked(s: []const u8, i: usize) ?u8 {
    if (s[i] == '%' and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
        return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch unreachable;
    }
    return null;
}

/// `parseUnsigned` takes no sign, and two bytes leave no room for a `_`.
pub fn unsigned(s: []const u8, i: usize) ?u8 {
    if (s[i] == '%') return std.fmt.parseUnsigned(u8, s[i + 1 .. i + 3], 16) catch null;
    return null;
}

/// A color after a '#', not an escape.
pub fn color(s: []const u8) ?u24 {
    if (s[0] == '#') return std.fmt.parseInt(u24, s[1..], 16) catch null;
    return null;
}

test "a test's own decode" {
    const s = "%41";
    try std.testing.expectEqual(0x41, try std.fmt.parseInt(u8, s[1..3], 16));
}

comptime {
    _ = &percentDecode;
    _ = &formatRaw;
    _ = &lastEscape;
    _ = &strict;
    _ = &checked;
    _ = &unsigned;
    _ = &color;
}

// error
//
// :17:33: error: `std.fmt.parseInt` reads `s[i + 1 .. i + 3]`, a percent-escape, and takes `+5` and `-0` as well as two hex digits, where it is two hex digits alone (RFC 3986): `%+5` reads as byte 5 and `%-0` as a NUL, where a URL reader that refuses them reads the name, password or path otherwise
// :30:19: error: `std.fmt.parseInt` reads `text[index..][0..2]`, a percent-escape, and takes `+5` and `-0` as well as two hex digits, where it is two hex digits alone (RFC 3986): `%+5` reads as byte 5 and `%-0` as a NUL, where a URL reader that refuses them reads the name, password or path otherwise
// :42:33: error: `std.fmt.parseInt` reads `maybe[1..]`, a percent-escape, and takes `+5` and `-0` as well as two hex digits, where it is two hex digits alone (RFC 3986): `%+5` reads as byte 5 and `%-0` as a NUL, where a URL reader that refuses them reads the name, password or path otherwise
