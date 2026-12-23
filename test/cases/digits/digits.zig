// A number read out of text a digit at a time, in a loop that ends only
// where the text or its digits do (#515): enough digits overflow it, and
// whoever writes the text picks how many there are.
const std = @import("std");

/// The width a format asks for: 12 in "12d". Held to 64, too late.
pub fn width(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) n = n * 10 + (text[i] - '0');
    return @min(n, 64);
}

/// The parameters of an escape sequence, "1;31".
pub const Params = struct {
    bytes: []const u8,
    idx: usize = 0,

    pub fn next(p: *Params) ?u8 {
        var value: u8 = 0;
        while (p.idx < p.bytes.len) {
            defer p.idx += 1;
            const b = p.bytes[p.idx];
            switch (b) {
                '0'...'9' => {
                    value = value * 10 + (b - '0');
                    if (p.idx == p.bytes.len - 1) return value;
                },
                ';' => return value,
                else => return null,
            }
        }
        return null;
    }
};

// Not reported.

/// Bounded in the loop.
pub fn bounded(text: []const u8) error{TooBig}!usize {
    var n: usize = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) break;
        n = n * 10 + (c - '0');
        if (n > 4096) return error.TooBig;
    }
    return n;
}

/// Saturating.
pub fn saturated(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| n = n *| 10 +| (c -| '0');
    return n;
}

/// The length held first: nine digits fit a u32.
pub fn short(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 9) return null;
    var n: u32 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

/// Given two characters or four, by every call there is.
fn number(text: []const u8) ?u16 {
    var n: u16 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

pub fn year(date: *const [10]u8) ?u16 {
    return number(date[0..4]);
}

pub fn month(date: *const [10]u8) ?u16 {
    return number(date[5..7]);
}

comptime {
    _ = &width;
    _ = &Params.next;
    _ = &bounded;
    _ = &saturated;
    _ = &short;
    _ = &year;
    _ = &month;
}

// error
//
// :10:68: error: `n = n * 10 + (text[i] - '0')` reads as many digits as `text` holds, with nothing in the loop to bound them, and `n`, a `usize`, can overflow from 20 of them: a panic in Debug and ReleaseSafe, a wrong number in ReleaseFast, for whoever writes the text
// :26:21: error: `value = value * 10 + (b - '0')` reads as many digits as `p.bytes` holds, with nothing in the loop to bound them, and `value`, a `u8`, can overflow from 3 of them: a panic in Debug and ReleaseSafe, a wrong number in ReleaseFast, for whoever writes the text
