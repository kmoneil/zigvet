const std = @import("std");

pub fn order(items: []u32, seed: u64) []u32 {
    var prng: std.Random.DefaultPrng = .init(seed);
    prng.random().shuffle(u32, items);
    return items;
}

// hint
//
// -    prng.random().shuffle(u32, items);
// +    prng.random().shuffleWithIndex(u32, items, u64);
