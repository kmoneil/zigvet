const std = @import("std");

pub const Shape = enum { deep, wide, flat };

pub fn shape(seed: u64) Shape {
    var prng: std.Random.DefaultPrng = .init(seed);
    return prng.random().enumValue(Shape);
}

// hint
//
// -    return prng.random().enumValue(Shape);
// +    return prng.random().enumValueWithIndex(Shape, u64);
