// A field of a time split on ':' and read with `parseInt`, which takes a
// sign and a `_` between digits (#389). RFC 3339 has `time-hour`,
// `time-minute` and `time-second` as digits alone, and a field of a split
// has no fixed width to leave the `_` out: `+9:0_5:-0` reads as 9:05:00.
const std = @import("std");

const Time = struct { hour: u8 = 0, minute: u8 = 0, second: u8 = 0 };

/// The issue's own: `09:00`, `9:30:15`.
pub fn clock(t: *Time, text: []const u8) bool {
    var fields = std.mem.splitScalar(u8, text, ':');
    t.hour = std.fmt.parseInt(u8, fields.next().?, 10) catch return false;
    t.minute = std.fmt.parseInt(u8, fields.next() orelse return false, 10) catch return false;
    if (fields.next()) |s| t.second = std.fmt.parseInt(u8, s, 10) catch return false;
    return fields.next() == null and t.hour < 24 and t.minute < 60 and t.second < 61;
}

/// Known by where the fields are stored, the second with the hour, and
/// read unsigned, which still takes `0_5`.
pub fn read(t: *Time, text: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, ':');
    t.hour = try std.fmt.parseUnsigned(u8, it.first(), 10);
    t.second = try std.fmt.parseUnsigned(u8, it.next() orelse return error.InvalidTime, 10);
}

// Not reported.

/// A position, `file:line:col`: no name says time.
pub fn position(loc: []const u8) !struct { u32, u32 } {
    var parts = std.mem.splitScalar(u8, loc, ':');
    _ = parts.first();
    const line = try std.fmt.parseInt(u32, parts.next() orelse return error.Invalid, 10);
    const col = try std.fmt.parseInt(u32, parts.next() orelse return error.Invalid, 10);
    return .{ line, col };
}

/// The whole text checked first: each field is digits.
pub fn strict(t: *Time, text: []const u8) bool {
    for (text) |c| if (c != ':' and !std.ascii.isDigit(c)) return false;
    var fields = std.mem.splitScalar(u8, text, ':');
    t.hour = std.fmt.parseInt(u8, fields.next().?, 10) catch return false;
    t.minute = std.fmt.parseInt(u8, fields.next() orelse return false, 10) catch return false;
    return fields.next() == null;
}

/// A pair split on ':' whose second field is named for its place.
pub fn pair(text: []const u8) !u16 {
    var it = std.mem.splitScalar(u8, text, ':');
    _ = it.first();
    const second = try std.fmt.parseInt(u16, it.next() orelse return error.Invalid, 10);
    return second;
}

test "a test's own read" {
    var it = std.mem.splitScalar(u8, "9:30", ':');
    const hour = try std.fmt.parseInt(u8, it.first(), 10);
    try std.testing.expectEqual(9, hour);
}

comptime {
    _ = &clock;
    _ = &read;
    _ = &position;
    _ = &strict;
    _ = &pair;
}

// error
//
// :12:14: error: `std.fmt.parseInt` reads `fields.next().?`, a field of a time split on `:`, and takes `+9`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 3339): `+9:0_5` reads as 9:05 and `-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :13:16: error: `std.fmt.parseInt` reads `fields.next() orelse return false`, a field of a time split on `:`, and takes `+9`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 3339): `+9:0_5` reads as 9:05 and `-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :14:39: error: `std.fmt.parseInt` reads `s`, a field of a time split on `:`, and takes `+9`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 3339): `+9:0_5` reads as 9:05 and `-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
// :22:18: error: `std.fmt.parseUnsigned` reads `it.first()`, a field of a time split on `:`, and takes `0_5` as well as digits, where it is digits alone (RFC 3339): `9:0_5` reads as 9:05, where a reader that refuses it, as RFC 3339 has it, finds no time in the same text
// :23:20: error: `std.fmt.parseUnsigned` reads `it.next() orelse return error.InvalidTime`, a field of a time split on `:`, and takes `0_5` as well as digits, where it is digits alone (RFC 3339): `9:0_5` reads as 9:05, where a reader that refuses it, as RFC 3339 has it, finds no time in the same text
