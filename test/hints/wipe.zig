const std = @import("std");

extern fn use(p: [*]const u8, n: usize) u32;

fn signIn() u32 {
    var secret: [64]u8 = undefined;
    defer @memset(&secret, 0);
    return use(&secret, 64);
}

// hint
//
// -    defer @memset(&secret, 0);
// +    defer std.crypto.secureZero(u8, &secret);
