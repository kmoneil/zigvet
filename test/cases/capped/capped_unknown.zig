// `@min` keeps a float's type, so arithmetic on `@min(x, N)` narrows only
// when `x` is an unsigned integer. Where the file does not show `x`'s
// type, it may be a float, and nothing is reported (#359): a field of a
// struct from another file, a call's result, an `anytype`.
const std = @import("std");

const Complex = std.math.Complex(f64);

/// A field of a struct the file does not declare: `re` is an f64, and so
/// is `@min(z.re, 21) * 10`.
pub fn tenths(z: Complex) f64 {
    return @min(z.re, 21) * 10;
}

/// A call's result: `magnitude` returns an f64.
pub fn scaled(z: Complex) f64 {
    return @min(z.magnitude(), 21) * 10;
}

/// Each element of a slice a call returns: an f64.
pub fn total(bytes: []const u8) u32 {
    var sum: u32 = 0;
    for (std.mem.bytesAsSlice(f64, bytes)) |x| sum += @as(u32, @trunc(@min(x, 21) * 10));
    return sum;
}

/// An `anytype`, given an f64 below.
pub fn any(x: anytype) @TypeOf(x) {
    return @min(x, 21) * 10;
}

/// A local set to the call, with no type written, takes the call's f64.
pub fn local(z: Complex) f64 {
    const capped = @min(z.re, 21);
    return capped * 10;
}

test {
    const z: Complex = .init(100, 0);
    try std.testing.expectEqual(210, tenths(z));
    try std.testing.expectEqual(210, scaled(z));
    try std.testing.expectEqual(210, any(@as(f64, 100)));
    try std.testing.expectEqual(210, local(z));
    const xs = [_]f64{ 2.5, 100 };
    try std.testing.expectEqual(235, total(std.mem.sliceAsBytes(&xs)));
}

// compile
