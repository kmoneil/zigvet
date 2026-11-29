// A local declared inside a block is gone at the block's `}`: a slice of it
// kept in a local that outlives the block, through a labeled block's
// `break` or a store to a local declared before the block, points at
// memory past the end of its scope (#278). It works only while the
// compiler gives every local its own stack slot.
const std = @import("std");

fn labeled(n: u8) usize {
    const s = blk: {
        var buf: [16]u8 = undefined;
        break :blk std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
    };
    return s.len;
}

fn plain(n: u8) usize {
    var s: []const u8 = "";
    {
        var buf: [16]u8 = undefined;
        s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
    }
    return s.len;
}

// Not reported: the buffer declared where the slice is, which outlives it;
// and a slice used only inside the block.
fn same(n: u8) usize {
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
    return s.len;
}
fn inside(n: u8) usize {
    var s: []const u8 = "";
    var total: usize = 0;
    {
        var buf: [16]u8 = undefined;
        s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
        total += s.len;
    }
    return total;
}

comptime {
    _ = &labeled;
    _ = &plain;
    _ = &same;
    _ = &inside;
}

// error
//
// :11:37: error: address of local 'buf' made here leaves its block through local 's'
// :20:30: error: address of local 'buf' made here leaves its block through local 's'
