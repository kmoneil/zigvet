const std = @import("std");

const Thing = struct {
    gpa: std.mem.Allocator,
    count: u32,
    extra: ?[]u8 = null,

    fn deinit(t: *Thing) void {
        if (t.extra) |e| t.gpa.free(e);
        t.gpa.destroy(t);
    }
};

pub fn make(gpa: std.mem.Allocator, count: u32) !*Thing {
    const t = try gpa.create(Thing);
    t.gpa = gpa;
    t.count = count;
    return t;
}

// hint
//
// -    t.gpa = gpa;
// -    t.count = count;
// +    t.* = .{ .gpa = gpa, .count = count };
