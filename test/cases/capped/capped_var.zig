// A `var` set to `@min(x, N)` with no type written keeps the narrow type
// whatever is stored in it later (#516): `i` is a u3, the narrowest type
// that holds 4, and a loop's own step on it overflows.
const std = @import("std");

/// Adds up `items` past the first four, four at a time. In ReleaseFast
/// `i + 4` wraps to 0 and the loop never ends.
pub fn sum(items: []const u32) u32 {
    var total: u32 = 0;
    var i = @min(4, items.len);
    while (i + 4 <= items.len) : (i += 4) {
        for (items[i..][0..4]) |item| total += item;
    }
    return total;
}

/// One more line, for "and 9 more".
pub fn lines(items: []const u32) usize {
    var shown = @min(items.len, 3);
    if (items.len > 3) shown += 1;
    return shown;
}

/// Counted down from 4, it is 3 at the most here, and 12 is past a u3.
pub fn backwards(items: []const u32) u32 {
    var total: u32 = 0;
    var i = @min(items.len, 4);
    while (i > 0) {
        i -= 1;
        total += items[i] << i * 4;
    }
    return total;
}

// Not reported.

/// The type written.
pub fn typed(items: []const u32) u32 {
    var total: u32 = 0;
    var i: usize = @min(4, items.len);
    while (i + 4 <= items.len) : (i += 4) {
        for (items[i..][0..4]) |item| total += item;
    }
    return total;
}

/// The loop's condition holds it under 3, and a u2 holds 3.
pub fn padded(line: []const u8, out: *[3]u8) void {
    var i = @min(line.len, 3);
    @memcpy(out[0..i], line[0..i]);
    while (i < 3) : (i += 1) out[i] = ' ';
}

/// Counted down, it is 2 at the most when 1 is added.
pub fn numbered(items: []const u32) u32 {
    var total: u32 = 0;
    var i = @min(items.len, 3);
    while (i > 0) {
        i -= 1;
        total += items[i] * (i + 1);
    }
    return total;
}

/// What the call returned is gone.
pub fn restarted(items: []const u32) u32 {
    var i = @min(items.len, 3);
    const last = items[i];
    i = 0;
    return last + items[i + 1];
}

comptime {
    _ = &sum;
    _ = &lines;
    _ = &backwards;
    _ = &typed;
    _ = &padded;
    _ = &numbered;
    _ = &restarted;
}

// error
//
// :11:12: error: `i + 4` is computed in u3, the type `i` takes from `@min(4, items.len)` with none written, the narrowest that holds the 4 the call can return, and overflows when the call returns 4 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :11:35: error: `i += 4` is computed in u3, the type `i` takes from `@min(4, items.len)` with none written, the narrowest that holds the 4 the call can return, and overflows when the call returns 4 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :20:24: error: `shown += 1` is computed in u2, the type `shown` takes from `@min(items.len, 3)` with none written, the narrowest that holds the 3 the call can return, and overflows when the call returns 3 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :30:30: error: `i * 4` is computed in u3, the type `i` takes from `@min(items.len, 4)` with none written, the narrowest that holds the 4 the call can return, and overflows when the call returns 3 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
