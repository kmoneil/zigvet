const std = @import("std");

/// What a table is probed with: the same seed gives the same start.
pub fn start(seed: u64) usize {
    var prng: std.Random.DefaultPrng = .init(seed);
    return prng.random().int(usize);
}

// hint
//
// -    return prng.random().int(usize);
// +    return @as(usize, @truncate(prng.random().int(u64)));
