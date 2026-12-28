const std = @import("std");

/// Ten numbers under 1000: the same seed gives the same ten.
pub fn drawn(seed: u64, out: *[10]usize) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (out) |*n| n.* = random.uintLessThan(usize, 1000);
}

// hint
//
// -    for (out) |*n| n.* = random.uintLessThan(usize, 1000);
// +    for (out) |*n| n.* = @as(usize, @intCast(random.uintLessThan(u64, 1000)));
