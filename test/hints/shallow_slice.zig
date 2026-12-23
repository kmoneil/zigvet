const std = @import("std");

const Named = struct { name: []u8 };

fn check(gpa: std.mem.Allocator) !void {
    gpa.free(try gpa.alloc(u8, 8));
}

pub fn make(gpa: std.mem.Allocator) !*Named {
    const t = try gpa.create(Named);
    errdefer gpa.destroy(t);
    t.name = try gpa.dupe(u8, "x");
    try check(gpa);
    return t;
}

// hint
//
// -    t.name = try gpa.dupe(u8, "x");
// +    t.name = try gpa.dupe(u8, "x");
// +    errdefer gpa.free(t.name);
