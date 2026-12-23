const std = @import("std");

fn serverHello(hsd: *std.crypto.tls.Decoder) []u8 {
    const len = hsd.decode(u8);
    hsd.ensure(len + 2) catch return &.{};
    return hsd.slice(len);
}

// hint
//
// -    hsd.ensure(len + 2) catch return &.{};
// +    hsd.ensure(@as(usize, len) + 2) catch return &.{};
