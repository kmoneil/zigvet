const std = @import("std");

fn hello(gpa: std.mem.Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var w = aw.writer;
    try w.writeAll("hello");
    return aw.toOwnedSlice();
}

// hint
//
// -    var w = aw.writer;
// +    const w = &aw.writer;
