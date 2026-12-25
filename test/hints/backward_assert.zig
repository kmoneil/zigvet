const std = @import("std");

/// The place of the greatest, of one or more.
pub fn greatest(items: []const u32) usize {
    var best: usize = 0;
    for (1..items.len) |i| {
        if (items[i] > items[best]) best = i;
    }
    return best;
}

test greatest {
    try std.testing.expectEqual(1, greatest(&.{ 1, 3, 2 }));
}

// hint
//
// -    var best: usize = 0;
// +    std.debug.assert(items.len > 0);
// +    var best: usize = 0;
