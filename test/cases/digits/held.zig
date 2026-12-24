// A number read a digit at a time out of a text whose length is held, by
// more than one comparison with the text's own `.len`: without the zeros
// it starts with (#522), or in the function that returned it (#523).
const std = @import("std");

/// Leading zeros are any number of digits and nothing: 39 digits after
/// them can be past an i128, and 38 cannot.
pub fn whole(text: []const u8) error{TooLong}!i128 {
    if (std.mem.trimStart(u8, text, "0").len > 38) return error.TooLong;
    var n: i128 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

/// The same through a name, in a function that others read with.
pub fn count(text: []const u8) error{TooLong}!u64 {
    const digits = std.mem.trimStart(u8, text, "0");
    if (digits.len > 19) return error.TooLong;
    return read(text);
}

fn read(text: []const u8) u64 {
    var n: u64 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

/// The hour and the minute of "9:41", two digits at the most.
fn split(text: []const u8) ?[2][]const u8 {
    var parts: [2][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, text, ':');
    for (&parts) |*part| part.* = it.next() orelse return null;
    if (it.next() != null) return null;
    if (parts[0].len > 2 or parts[1].len != 2) return null;
    return parts;
}

fn two(text: []const u8) u8 {
    var n: u8 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

pub fn minutes(text: []const u8) ?u16 {
    const parts = split(text) orelse return null;
    return @as(u16, two(parts[0])) * 60 + two(parts[1]);
}

// Reported.

/// One digit too many.
pub fn long(text: []const u8) error{TooLong}!i128 {
    if (std.mem.trimStart(u8, text, "0").len > 39) return error.TooLong;
    var n: i128 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

/// The zeros at the end are digits like the rest.
pub fn end(text: []const u8) error{TooLong}!u64 {
    if (std.mem.trimEnd(u8, text, "0").len > 19) return error.TooLong;
    var n: u64 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

/// The hour is held, and the minute is not.
fn half(text: []const u8) ?[2][]const u8 {
    const at = std.mem.findScalar(u8, text, ':') orelse return null;
    const parts: [2][]const u8 = .{ text[0..at], text[at + 1 ..] };
    if (parts[0].len > 2) return null;
    return parts;
}

fn minute(text: []const u8) u8 {
    var n: u8 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

pub fn past(text: []const u8) ?u8 {
    const parts = half(text) orelse return null;
    return minute(parts[1]);
}

comptime {
    _ = &whole;
    _ = &count;
    _ = &minutes;
    _ = &long;
    _ = &end;
    _ = &past;
}

test "what is not reported does not overflow" {
    const zeros: [500]u8 = @splat('0');
    const nines: [38]u8 = @splat('9');
    try std.testing.expectEqual(99999999999999999999999999999999999999, try whole(&zeros ++ &nines));
    try std.testing.expectError(error.TooLong, whole("1" ++ &nines));
    try std.testing.expectEqual(9999999999999999999, try count(&zeros ++ nines[0..19]));
    try std.testing.expectEqual(99 * 60 + 99, minutes("99:99"));
    try std.testing.expectEqual(null, minutes("999:99"));
}

// error
//
// :55:20: error: `n = n * 10 + (c - '0')` reads as many digits as `text` holds, with nothing in the loop to bound them, and `n`, a `i128`, can overflow from 39 of them: a panic in Debug and ReleaseSafe, a wrong number in ReleaseFast, for whoever writes the text
// :63:20: error: `n = n * 10 + (c - '0')` reads as many digits as `text` holds, with nothing in the loop to bound them, and `n`, a `u64`, can overflow from 20 of them: a panic in Debug and ReleaseSafe, a wrong number in ReleaseFast, for whoever writes the text
// :77:20: error: `n = n * 10 + (c - '0')` reads as many digits as `text` holds, with nothing in the loop to bound them, and `n`, a `u8`, can overflow from 3 of them: a panic in Debug and ReleaseSafe, a wrong number in ReleaseFast, for whoever writes the text
