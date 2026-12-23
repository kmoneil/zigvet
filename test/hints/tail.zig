const std = @import("std");
const builtin = @import("builtin");

fn rest(xs: []const u8, i: usize) usize {
    for (xs[i..], i..) |x, j| {
        if (x == 0) return j;
    }
    return xs.len;
}

pub fn scan(xs: []const u8, start: usize) usize {
    return @call(.always_tail, rest, .{ xs, start });
}

// hint
//
// -fn rest(xs: []const u8, i: usize) usize {
// +const tail: std.lang.CallModifier = if (builtin.zig_backend == .stage2_llvm) .always_tail else .auto;
// +
// +fn rest(xs: []const u8, i: usize) usize {
//
// -    return @call(.always_tail, rest, .{ xs, start });
// +    return @call(tail, rest, .{ xs, start });
