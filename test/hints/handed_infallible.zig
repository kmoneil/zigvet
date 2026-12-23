const std = @import("std");

const Pending = struct {
    gpa: std.mem.Allocator,
    url: []u8,

    fn init(gpa: std.mem.Allocator, url: []u8) Pending {
        return .{ .gpa = gpa, .url = url };
    }

    fn close(p: *Pending) void {
        p.gpa.free(p.url);
    }
};

fn check(gpa: std.mem.Allocator) !void {
    gpa.free(try gpa.alloc(u8, 1));
}

fn prepare(gpa: std.mem.Allocator, href: []const u8) !Pending {
    const url = try gpa.dupe(u8, href);
    errdefer gpa.free(url);
    var p = Pending.init(gpa, url);
    errdefer p.close();
    try check(gpa);
    return p;
}

// hint
//
// -    errdefer gpa.free(url);
// -    var p = Pending.init(gpa, url);
// +    var p = blk: {
// +        errdefer gpa.free(url);
// +        break :blk Pending.init(gpa, url);
// +    };
