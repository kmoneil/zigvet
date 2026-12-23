const std = @import("std");

fn first(gpa: std.mem.Allocator, n: usize) !u8 {
    const buf = try gpa.alloc(u8, n);
    const more = try gpa.alloc(u8, n);
    gpa.free(more);
    const b = buf[0];
    gpa.free(buf);
    return b;
}

// hint
//
// -    const buf = try gpa.alloc(u8, n);
// +    const buf = try gpa.alloc(u8, n);
// +    defer gpa.free(buf);
//
// -    gpa.free(buf);
