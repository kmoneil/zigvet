// Data made from a seed by draws of a `usize`, which are other draws where a
// usize is 32 bits, so the seed names other data there (#506).
const std = @import("std");

/// Ten numbers under 1000 from a seed: the same seed is meant to give the
/// same ten everywhere, so that a failing seed can be run again.
fn drawn(seed: u64, out: *[10]usize) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (out) |*n| n.* = random.uintLessThan(usize, 1000);
}

/// Words enough like text to compress, from `seed`.
fn wordsText(buf: []u8, seed: u64) []u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const words = [_][]const u8{ "the ", "best ", "of ", "times, ", "it ", "was " };
    var n: usize = 0;
    while (true) {
        const word = words[prng.random().uintLessThan(usize, words.len)];
        if (n + word.len > buf.len) return buf[0..n];
        @memcpy(buf[n..][0..word.len], word);
        n += word.len;
    }
}

const Shape = enum { deep, wide, flat };
const Tree = struct { shape: Shape, order: [8]u8, sizes: [8]usize };

/// The draws are in a function of its own, and std draws an index.
fn tree(seed: u64) Tree {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var made: Tree = .{ .shape = random.enumValue(Shape), .order = .{ 0, 1, 2, 3, 4, 5, 6, 7 }, .sizes = undefined };
    random.shuffle(u8, &made.order);
    for (&made.sizes) |*size| size.* = sizeOf(random);
    return made;
}

fn sizeOf(random: std.Random) usize {
    return if (random.boolean()) 0 else random.int(usize) % 100;
}

/// The same on every target.
fn everywhere(seed: u64, out: *[10]usize) Shape {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (out) |*n| n.* = @intCast(random.uintLessThan(u64, 1000));
    return random.enumValueWithIndex(Shape, u64);
}

/// Checks as it draws: another sequence is as good.
fn sorted(seed: u64) !usize {
    var prng: std.Random.DefaultPrng = .init(seed);
    var items: [32]u8 = undefined;
    prng.random().bytes(&items);
    std.mem.sort(u8, &items, {}, std.sort.asc(u8));
    const at = prng.random().uintLessThan(usize, items.len - 1);
    try std.testing.expect(items[at] <= items[at + 1]);
    return at;
}

test "each of a seed, twice" {
    var a: [10]usize = undefined;
    var b: [10]usize = undefined;
    drawn(1, &a);
    drawn(1, &b);
    try std.testing.expectEqual(a, b);
    try std.testing.expectEqual(everywhere(1, &a), everywhere(1, &b));
    try std.testing.expectEqual(a, b);
    var one: [64]u8 = undefined;
    var two: [64]u8 = undefined;
    try std.testing.expectEqualStrings(wordsText(&one, 2), wordsText(&two, 2));
    try std.testing.expectEqual(tree(3), tree(3));
    _ = try sorted(4);
}

// error
//
// :10:26: error: `drawn` writes data made from a seed, and `random.uintLessThan(usize, 1000)` draws a `usize`: 8 bytes from the generator on a 64-bit target and 4 on a 32-bit one, such as wasm32, where the same seed then gives other data
// :19:28: error: `wordsText` returns data made from a seed, and `prng.random().uintLessThan(usize, words.len)` draws a `usize`: 8 bytes from the generator on a 64-bit target and 4 on a 32-bit one, such as wasm32, where the same seed then gives other data
// :33:34: error: `tree` returns data made from a seed, and `random.enumValue(Shape)` draws its index as a `usize`, as 2 more here do: 8 bytes from the generator on a 64-bit target and 4 on a 32-bit one, such as wasm32, where the same seed then gives other data
