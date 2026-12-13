// A field of a date or a time read with `parseInt`, which takes a sign
// and a `_` between digits (#362). RFC 3339 has each field as digits
// alone (`date-fullyear = 4DIGIT`, `date-month = 2DIGIT`), and a reader
// beside it that refuses `2026-+1-05` finds no time where this one finds
// January 5.
const std = @import("std");

/// The issue's own: RFC 3339 `YYYY-MM-DDTHH:MM:SS`.
pub fn parse(text: []const u8) ?[6]i64 {
    if (text.len < 19 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null;
    const year = std.fmt.parseInt(i64, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, text[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, text[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, text[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, text[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;
    return .{ year, month, day, hour, minute, second };
}

/// A year read unsigned, which takes `2_26` but no sign.
pub fn yearOf(text: []const u8) ?u16 {
    if (text.len < 5 or text[4] != '-') return null;
    return std.fmt.parseUnsigned(u16, text[0..4], 10) catch null;
}

// Not reported.

/// Every byte but the separators checked first.
pub fn strict(text: []const u8) ?[3]u16 {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
    for (text, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return null;
    return .{
        std.fmt.parseInt(u16, text[0..4], 10) catch return null,
        std.fmt.parseInt(u16, text[5..7], 10) catch return null,
        std.fmt.parseInt(u16, text[8..10], 10) catch return null,
    };
}

/// The same check after the fields are read: the text is refused all
/// the same.
pub fn dateOk(text: []const u8) bool {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return false;
    const year = std.fmt.parseUnsigned(u16, text[0..4], 10) catch return false;
    const month = std.fmt.parseUnsigned(u8, text[5..7], 10) catch return false;
    for (text, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return false;
    return year > 0 and month >= 1 and month <= 12;
}

/// Two bytes read unsigned: no sign, and no room for a `_`.
pub fn monthOf(text: []const u8) ?u8 {
    if (text.len < 7 or text[4] != '-') return null;
    return std.fmt.parseUnsigned(u8, text[5..7], 10) catch null;
}

/// A file name's 13-digit time and 5-digit count: not a date's widths.
pub fn runName(name: []const u8) ?[2]i64 {
    if (name.len != 19 or name[13] != '-') return null;
    return .{
        std.fmt.parseInt(i64, name[0..13], 10) catch return null,
        std.fmt.parseInt(i64, name[14..19], 10) catch return null,
    };
}

test "a test's own read" {
    const s = "2026-01-05";
    if (s[4] != '-') return error.TestUnexpectedResult;
    try std.testing.expectEqual(1, try std.fmt.parseInt(u8, s[5..7], 10));
}

comptime {
    _ = &parse;
    _ = &yearOf;
    _ = &strict;
    _ = &dateOk;
    _ = &monthOf;
    _ = &runName;
}

// error
//
// :11:18: error: `std.fmt.parseInt` reads `text[0..4]`, a year, and takes `+226` and `2_26` as well as digits, where it is four digits alone (RFC 3339): `+226-01-01` and `2_26-01-01` read as the year 226, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :12:19: error: `std.fmt.parseInt` reads `text[5..7]`, two digits of a date or a time, and takes `+1` and `-0` as well as digits, where it is two digits alone (RFC 3339): `2026-+1-05` reads as January 5 and `T-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :13:17: error: `std.fmt.parseInt` reads `text[8..10]`, two digits of a date or a time, and takes `+1` and `-0` as well as digits, where it is two digits alone (RFC 3339): `2026-+1-05` reads as January 5 and `T-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :14:18: error: `std.fmt.parseInt` reads `text[11..13]`, two digits of a date or a time, and takes `+1` and `-0` as well as digits, where it is two digits alone (RFC 3339): `2026-+1-05` reads as January 5 and `T-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :15:20: error: `std.fmt.parseInt` reads `text[14..16]`, two digits of a date or a time, and takes `+1` and `-0` as well as digits, where it is two digits alone (RFC 3339): `2026-+1-05` reads as January 5 and `T-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :16:20: error: `std.fmt.parseInt` reads `text[17..19]`, two digits of a date or a time, and takes `+1` and `-0` as well as digits, where it is two digits alone (RFC 3339): `2026-+1-05` reads as January 5 and `T-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :25:12: error: `std.fmt.parseUnsigned` reads `text[0..4]`, a year, and takes `2_26` as well as digits, where it is four digits alone (RFC 3339): `2_26-01-01` reads as the year 226, where a reader that refuses it, as RFC 3339 has it, finds no time in the same text
