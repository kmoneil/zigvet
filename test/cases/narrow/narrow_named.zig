// A u16 times a constant passed as the value of a call that names a wider
// type (#442). `put` is the issue's: a sound's byte rate, written as the
// 32 bits its header has for it. 48000 fits a u16, so the product is made
// in u16 and only its result is widened to the u32 the call names: it
// panics with `integer overflow` from a block of 2 bytes. `File.header`
// gives the same product to a function of the file's own, whose parameter
// has the type the call gives it.
const std = @import("std");

pub fn put(out: *[4]u8, block_align: u16) void {
    std.mem.writeInt(u32, out, 48000 * block_align, .little);
}

const File = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,

    fn int(f: *File, comptime T: type, value: T) void {
        std.mem.writeInt(T, f.bytes[f.len..][0..@sizeOf(T)], value, .little);
        f.len += @sizeOf(T);
    }

    pub fn header(f: *File, channels: u16, depth: u16) void {
        f.int(u32, 48000 * channels * (depth / 8));
    }

    // Not reported: the type the call names is the operand's own, so the
    // sum is narrow by design, as a count of 16 bits is.
    pub fn count(f: *File, tracks: u16) void {
        f.int(u16, tracks + 1);
    }

    // Not reported: widened before the arithmetic.
    pub fn rate(f: *File, channels: u16, depth: u16) void {
        f.int(u32, 48000 * @as(u32, channels) * (depth / 8));
    }
};

// Not reported: the type named is the operand's own.
pub fn putShort(out: *[2]u8, tracks: u16) void {
    std.mem.writeInt(u16, out, tracks + 1, .little);
}

comptime {
    _ = &put;
    _ = &File.header;
    _ = &File.count;
    _ = &File.rate;
    _ = &putShort;
}

// error
//
// :11:32: error: `48000 * block_align` is computed in u16, `block_align`'s type, and overflows from `block_align` = 2, before it is widened to the `u32` the call to `std.mem.writeInt` names
// :24:20: error: `48000 * channels` is computed in u16, `channels`'s type, and overflows from `channels` = 2, before it is widened to the `u32` the call to `f.int` names
