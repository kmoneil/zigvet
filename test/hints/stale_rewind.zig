const std = @import("std");

fn twoTries(buf: []u8) ![]u8 {
    var fba: std.heap.FixedBufferAllocator = .init(buf);
    const a = fba.allocator();
    const saved = fba;
    return a.alloc(u8, 64) catch {
        fba.end_index = 0;
        _ = saved;
        return a.alloc(u8, 8);
    };
}

// hint, in other words
//
// -        fba.end_index = 0;
// -        _ = saved;
// +        fba = saved;
