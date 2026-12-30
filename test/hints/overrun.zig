/// Eight bytes of `v`, at the start of `dst`.
pub fn store(dst: []u8, v: @Vector(8, u8)) void {
    const to: *align(1) @Vector(8, u8) = @ptrCast(dst[0..8]);
    to.* = v;
}

// hint
//
// -    const to: *align(1) @Vector(8, u8) = @ptrCast(dst[0..8]);
// +    const to: *align(1) [8]u8 = @ptrCast(dst[0..8]);
