// A u16 plus a constant stored where a wider type is written, computed in
// u16 (#418). `baseOf` is the issue's: a time base's numerator, one more
// than a 16-bit number from a file, as a field declared u32. `widened`
// gives the sum to a const annotated u32, and `Rate.set` assigns a product
// to a field. Each panics with `integer overflow` at the top of the u16,
// the one value the wider place was written to hold.
const std = @import("std");

const Base = struct { num: u32, den: u32 };

pub fn baseOf(bytes: *const [6]u8) Base {
    return .{
        .num = 1 + std.mem.readInt(u16, bytes[0..2], .little),
        .den = 1 + std.mem.readInt(u32, bytes[2..6], .little) % 100_000,
    };
}

pub fn widened(a: u16) u32 {
    const sum: u32 = a + 1;
    return sum;
}

pub const Rate = struct {
    per_second: u32 = 0,

    pub fn set(rate: *Rate, per_tick: u16) void {
        rate.per_second = per_tick * 50;
    }
};

// Not reported: the fixed forms; a sum stored in the same narrow type, or
// where no type is written; one whose operand a constant bounds; an
// operand that is itself a cast, of the type its author chose; and one
// known at compile time, where a sum that overflows does not compile.
pub fn baseOfFixed(bytes: *const [6]u8) Base {
    return .{
        .num = @as(u32, std.mem.readInt(u16, bytes[0..2], .little)) + 1,
        .den = 1 + std.mem.readInt(u32, bytes[2..6], .little) % 100_000,
    };
}

pub fn widenedFixed(a: u16) u32 {
    const sum: u32 = @as(u32, a) + 1;
    return sum;
}

pub fn next(a: u16) u16 {
    const sum: u16 = a + 1;
    return sum;
}

pub fn untyped(a: u16) u32 {
    const sum = a + 1;
    return sum;
}

pub fn below(depth: u8) u32 {
    if (depth > 100) return 0;
    const level: u32 = depth + 1;
    return level;
}

/// 3 to 10: three bits, widened to the u8 the sum is made in.
pub fn repeat(bits: u3) usize {
    const count: usize = @as(u8, bits) + 3;
    return count;
}

const max_depth: u8 = 12;

pub fn slots() u32 {
    const count: u32 = max_depth + 1;
    return count;
}

pub fn Poly(comptime eta: u8) type {
    return struct {
        pub fn bits() usize {
            const n: usize = 2 * eta;
            return n;
        }
    };
}

comptime {
    _ = &baseOf;
    _ = &widened;
    _ = &Rate.set;
    _ = &baseOfFixed;
    _ = &widenedFixed;
    _ = &next;
    _ = &untyped;
    _ = &below;
    _ = &repeat;
    _ = &slots;
    _ = &Poly(2).bits;
}

// error
//
// :13:16: error: `1 + std.mem.readInt(u16, bytes[0..2], .little)` is computed in u16, `std.mem.readInt(u16, bytes[0..2], .little)`'s type, and overflows from `std.mem.readInt(u16, bytes[0..2], .little)` = 65535, before it is widened to the `u32` the field `num` is declared with
// :19:22: error: `a + 1` is computed in u16, `a`'s type, and overflows from `a` = 65535, before it is widened to the `u32` `sum` is declared with
// :27:27: error: `per_tick * 50` is computed in u16, `per_tick`'s type, and overflows from `per_tick` = 1311, before it is widened to the `u32` `rate.per_second` is declared with
