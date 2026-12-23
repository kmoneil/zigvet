// A counter set to `@min(x, N)` with no type written is as narrow as N
// needs (#516): `i` is a u3, and a slice of eight takes it past 7.
const std = @import("std");

/// Whether anything but spaces follows the first four.
pub fn trailing(line: []const u8) bool {
    var i = @min(line.len, 4);
    while (i < line.len) : (i += 1) {
        if (line[i] != ' ') return true;
    }
    return false;
}

// Not reported.

/// The type written.
pub fn typed(line: []const u8) bool {
    var i: usize = @min(line.len, 4);
    while (i < line.len) : (i += 1) {
        if (line[i] != ' ') return true;
    }
    return false;
}

/// Held under what a u3 holds.
pub fn bounded(line: []const u8) bool {
    var i = @min(line.len, 4);
    while (i < line.len and i < 6) : (i += 1) {
        if (line[i] != ' ') return true;
    }
    return false;
}

comptime {
    _ = &trailing;
    _ = &typed;
    _ = &bounded;
}

// error
//
// :8:29: error: `i` is a u3, the type it takes from `@min(line.len, 4)` with none written, and `line.len` can be more than 7: `i < line.len` still holds at 7, so `i += 1` overflows
