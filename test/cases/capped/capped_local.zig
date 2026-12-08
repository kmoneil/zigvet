// A `const` set to `@min(x, N)` with no type written has the narrow type
// `@min` gives its result, so arithmetic on it is computed there just as
// it is straight on the call (#350): `chunks` is a u8, the narrowest type
// that holds 173, and `chunks * 32` overflows from 8.
const std = @import("std");

/// A loop over data in steps of at most 173 chunks of 32 bytes. In
/// ReleaseFast the product wraps, and for 8 chunks the loop moves on by
/// nothing, forever.
pub fn walk(data: []const u8) usize {
    var rest = data;
    var steps: usize = 0;
    while (rest.len >= 32) {
        const chunks = @min(rest.len / 32, 173);
        rest = rest[chunks * 32 ..];
        steps += 1;
    }
    return steps;
}

/// A shift on the local drops the bits it shifts out.
pub fn scaled(n: usize) usize {
    const most = @min(n, 100);
    return most << 2;
}

/// Each use is its own report, and one with room left is none.
pub fn twice(h: u32) u32 {
    const capped = @min(h, 11);
    const doubled: u32 = 2 * capped;
    const next: u32 = capped + 4;
    return doubled + next + (capped + 1) * 2;
}

// Not reported.

/// The local's type written: the call's result is widened into it.
pub fn typed(data: []const u8) usize {
    const chunks: usize = @min(data.len / 32, 173);
    return chunks * 32;
}

/// Widened at the use.
pub fn widened(h: u32) u32 {
    const capped = @min(h, 11);
    return 2 * @as(u32, capped);
}

/// An operand that is not a constant: the product takes u32.
pub fn runtime(h: u32, k: u32) u32 {
    const capped = @min(h, 11);
    return k * capped;
}

/// A signed argument: `@min` keeps i32, and so does the local.
pub fn signed(d: i32) i32 {
    const capped = @min(d, 100);
    return capped * 2;
}

/// Another local of the same name, in another function.
pub fn other(h: u32) u32 {
    const chunks = h / 32;
    return chunks * 32;
}

comptime {
    _ = &walk;
    _ = &scaled;
    _ = &twice;
    _ = &typed;
    _ = &widened;
    _ = &runtime;
    _ = &signed;
    _ = &other;
}

// error
//
// :15:21: error: `chunks * 32` is computed in u8, the type `chunks` takes from `@min(rest.len / 32, 173)` with none written, the narrowest that holds the 173 the call can return, and overflows when the call returns 8 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :24:12: error: `most << 2` is computed in u7, the type `most` takes from `@min(n, 100)` with none written, the narrowest that holds the 100 the call can return, and drops the bits it shifts out when the call returns 32 or more, in every build mode
// :30:26: error: `2 * capped` is computed in u4, the type `capped` takes from `@min(h, 11)` with none written, the narrowest that holds the 11 the call can return, and overflows when the call returns 8 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
// :32:29: error: `(capped + 1) * 2` is computed in u4, the type `capped` takes from `@min(h, 11)` with none written, the narrowest that holds the 11 the call can return, and overflows when the call returns 7 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
